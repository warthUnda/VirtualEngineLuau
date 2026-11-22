--!strict
--!native
--!optimize 2

--[=[
	@class CameraService
	Single-player OOP camera service managing virtual camera objects,
	desktop look/unlock input bindings, active camera singletons, and
	RenderStepped workspace camera locking.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage
const RunService = game:GetService("RunService") :: RunService
const UserInputService = game:GetService("UserInputService") :: UserInputService

-- Static References --
const IS_CLIENT = RunService:IsClient() :: boolean
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const UtilitiesFolder = SharedFolder:WaitForChild("Utilities")

-- Libraries --
const SystemsConfigs = require(SharedFolder:WaitForChild("SystemsConfigs"))
const CameraHelper = require(script.Parent.CameraHelper)

-- Configs --
const DEFAULT_CAMERA_CFRAME = SystemsConfigs.DefaultCameraCFrame :: CFrame
const DEFAULT_CAMERA_FOV = SystemsConfigs.DefaultCameraFOV :: number
const PLAYER_EYE_OFFSET = SystemsConfigs.CameraPlayerEyeOffset :: number
const EYE_OFFSET_VEC = Vector3.new(0, PLAYER_EYE_OFFSET, 0) :: Vector3
const MAX_PITCH_RAD = math.rad(SystemsConfigs.CameraMaxVerticalAngle :: number) :: number
const MOUSE_UNLOCK_KEY = SystemsConfigs.CameraMouseUnlockKey :: Enum.KeyCode
const FIXED_POSITION = SystemsConfigs.CameraFixedPosition :: Vector3

export type CameraObject = {
	ClassName: string,
	CameraCFrame: CFrame,
	CameraFOV: number,
	CameraType: Enum.CameraType,
	CameraSubject: Instance?,
	CameraView: string,
	CharacterVisibility: string,
	CameraRotation: Vector2,
	LockMouse: boolean,
	Host: BasePart?,
	Active: boolean,
	ConnectionList: { RBXScriptConnection },
	SetCFrame: (self: CameraObject, NewCFrame: CFrame) -> (),
	SetCameraView: (self: CameraObject, ViewType: string?) -> (),
	SetCameraHost: (self: CameraObject, NewHost: BasePart?) -> (),
	ChangeSensitivity: (self: CameraObject, Val: number) -> (),
	ChangeFOV: (self: CameraObject, Val: number) -> (),
	GetCFrame: (self: CameraObject) -> CFrame,
	GetFOV: (self: CameraObject) -> number,
	Destroy: (self: CameraObject) -> (),
}

-- Variables --
local ActiveCamera: CameraObject = nil :: any
local CachedPhysicsController: { GetPlayerPosition: () -> Vector3 }? = nil

-- Tables --
local CameraService = {
	CharacterVisibility = "None" :: string,
}
CameraService.__index = CameraService

-- Local Functions --

local function resolveCamera(Candidate: any): CameraObject
	if type(Candidate) == "table" and Candidate.ClassName == "CameraService" then
		return Candidate :: CameraObject
	end
	return ActiveCamera
end

local function disconnectAll(Connections: { RBXScriptConnection })
	for _, Connection: RBXScriptConnection in ipairs(Connections) do
		Connection:Disconnect()
	end
	table.clear(Connections)
end

local function stepCameraTransform(CamObj: CameraObject)
	if not CachedPhysicsController then
		const ResolvedPhysics: any = require(
			UtilitiesFolder:WaitForChild("Physics"):WaitForChild("Controller"):WaitForChild("PhysicsController")
		)
		CachedPhysicsController = ResolvedPhysics
	end
	const PhysicsMod = CachedPhysicsController :: { GetPlayerPosition: () -> Vector3 }
	const CustomHost = CamObj.Host :: BasePart?
	const EyePos = if CustomHost and CustomHost.Parent
		then CustomHost.Position
		else PhysicsMod.GetPlayerPosition() + EYE_OFFSET_VEC :: Vector3
	const Rot = CamObj.CameraRotation :: Vector2
	CamObj.CameraCFrame = CFrame.new(EyePos) * CFrame.fromEulerAnglesYXZ(Rot.Y, Rot.X, 0)
end

local function bindCameraInputs(CamObj: CameraObject)
	if not IS_CLIENT then
		return
	end

	const Connections = CamObj.ConnectionList
	table.insert(Connections, UserInputService.InputBegan:Connect(function(Input: InputObject, GameProcessed: boolean)
		if GameProcessed or Input.KeyCode ~= MOUSE_UNLOCK_KEY then
			return
		end
		CamObj.LockMouse = not CamObj.LockMouse
		UserInputService.MouseBehavior = if CamObj.LockMouse
			then Enum.MouseBehavior.LockCenter
			else Enum.MouseBehavior.Default
		UserInputService.MouseIconEnabled = not CamObj.LockMouse
	end))

	table.insert(Connections, UserInputService.InputChanged:Connect(function(Input: InputObject, GameProcessed: boolean)
		if GameProcessed or Input.UserInputState ~= Enum.UserInputState.Change then
			return
		end
		const RightHold = (CamObj.LockMouse or UserInputService:IsMouseButtonPressed(Enum.UserInputType.MouseButton2)) :: boolean
		if not RightHold then
			return
		end
		CamObj.CameraRotation = CameraHelper.ComputeLookRotation(CamObj.CameraRotation, Input.Delta, MAX_PITCH_RAD)
	end))

	table.insert(Connections, RunService.PostSimulation:Connect(function()
		stepCameraTransform(CamObj)
	end))
end

local function lockWorkspaceCamera(CamObj: CameraObject)
	if not IS_CLIENT then
		return
	end
	const ActiveWorkspaceCam = workspace.CurrentCamera
	if not ActiveWorkspaceCam then
		return
	end
	if ActiveWorkspaceCam.CameraType ~= Enum.CameraType.Scriptable then
		ActiveWorkspaceCam.CameraType = Enum.CameraType.Scriptable
	end
	const CurrentCF = CamObj.CameraCFrame :: CFrame
	const TargetRotation = CameraHelper.VectorsToRotation(
		CurrentCF.LookVector,
		CurrentCF.UpVector,
		CurrentCF.RightVector
	)
	ActiveWorkspaceCam.CFrame = CFrame.new(FIXED_POSITION) * TargetRotation
end

-- Functions --
-- ============================================================================
-- 1. OOP CAMERA CONSTRUCTOR & SINGLETON ACCESSORS
-- ============================================================================

--[=[
	Constructs a new OOP CameraService object.
	@param InitialCFrame CFrame? -- Optional initial camera CFrame (defaults to DefaultCameraCFrame).
	@param InitialFOV number? -- Optional initial vertical FOV in degrees (defaults to DefaultCameraFOV).
	@return CameraObject -- Newly constructed OOP CameraObject.
]=]
function CameraService.New(InitialCFrame: CFrame?, InitialFOV: number?): CameraObject
	const SeedCF = InitialCFrame or DEFAULT_CAMERA_CFRAME
	const RawCamera = {
		ClassName = "CameraService",
		CameraCFrame = SeedCF,
		CameraFOV = InitialFOV or DEFAULT_CAMERA_FOV,
		CameraType = Enum.CameraType.Scriptable,
		CameraSubject = nil :: Instance?,
		CameraView = "FirstPerson",
		CharacterVisibility = "None",
		CameraRotation = Vector2.zero,
		LockMouse = true,
		Host = nil :: BasePart?,
		Active = true,
		ConnectionList = {} :: { RBXScriptConnection },
	}
	const UntypedCam: any = setmetatable(RawCamera, CameraService)
	return UntypedCam :: CameraObject
end

--[=[
	Returns the active singleton OOP CameraObject managed by CameraService.
	@return CameraObject -- Active CameraObject instance.
]=]
function CameraService.GetActiveCamera(): CameraObject
	return ActiveCamera
end

--[=[
	Replaces the active singleton OOP CameraObject managed by CameraService.
	@param NewCamera CameraObject -- Target CameraObject to promote as active.
]=]
function CameraService.SetActiveCamera(NewCamera: CameraObject)
	ActiveCamera = NewCamera
	CameraService.CharacterVisibility = NewCamera.CharacterVisibility
end

-- ============================================================================
-- 2. OOP CAMERA INSTANCE & FACADE METHODS
-- ============================================================================

--[=[
	Updates the camera CFrame.
	@param self any -- OOP CameraObject or CameraService facade.
	@param NewCFrame CFrame -- Target world-space camera CFrame.
]=]
function CameraService.SetCFrame(self: any, NewCFrame: CFrame)
	resolveCamera(self).CameraCFrame = NewCFrame
end

--[=[
	Activates or resets the single-player first-person input controller on the target camera.
	@param self any -- OOP CameraObject or CameraService facade.
	@param ViewType string? -- Optional view mode ("Default" disables custom look; otherwise "FirstPerson").
]=]
function CameraService.SetCameraView(self: any, ViewType: string?)
	const CamObj = resolveCamera(self)
	const ResolvedView = ViewType or "FirstPerson"
	CamObj.CameraView = ResolvedView
	disconnectAll(CamObj.ConnectionList)

	if ResolvedView == "Default" then
		CamObj.LockMouse = false
		CamObj.CameraType = Enum.CameraType.Custom
		if IS_CLIENT then
			UserInputService.MouseBehavior = Enum.MouseBehavior.Default
			UserInputService.MouseIconEnabled = true
		end
		return
	end

	CamObj.LockMouse = true
	CamObj.CameraType = Enum.CameraType.Scriptable
	CamObj.CameraSubject = nil
	if IS_CLIENT then
		UserInputService.MouseBehavior = Enum.MouseBehavior.LockCenter
		UserInputService.MouseIconEnabled = false
	end
	bindCameraInputs(CamObj)
end

--[=[
	Redirects camera focus to an explicit BasePart or resets to the simulated player position when nil.
	@param self any -- OOP CameraObject or CameraService facade.
	@param NewHost BasePart? -- Target focus part, or nil to follow PhysicsController.
]=]
function CameraService.SetCameraHost(self: any, NewHost: BasePart?)
	resolveCamera(self).Host = NewHost
end

--[=[
	Sets UserInputService.MouseDeltaSensitivity to a positive multiplier.
	@param _self any -- OOP CameraObject or CameraService facade.
	@param Val number -- Sensitivity multiplier (> 0).
]=]
function CameraService.ChangeSensitivity(_self: any, Val: number)
	assert(type(Val) == "number" and Val > 0, "[CameraService] Sensitivity should be greater than 0.")
	if IS_CLIENT then
		UserInputService.MouseDeltaSensitivity = Val
	end
end

--[=[
	Immediately sets the vertical field of view in degrees.
	@param self any -- OOP CameraObject or CameraService facade.
	@param Val number -- Target FOV (> 0).
]=]
function CameraService.ChangeFOV(self: any, Val: number)
	assert(type(Val) == "number" and Val > 0, "[CameraService] FieldOfView should be greater than 0.")
	resolveCamera(self).CameraFOV = Val
end

--[=[
	Returns the target camera's current world-space CFrame.
	@param self any -- OOP CameraObject or CameraService facade.
	@return CFrame -- Current camera CFrame.
]=]
function CameraService.GetCFrame(self: any): CFrame
	return resolveCamera(self).CameraCFrame
end

--[=[
	Returns the target camera's vertical field of view in degrees.
	@param self any -- OOP CameraObject or CameraService facade.
	@return number -- Current vertical FOV in degrees.
]=]
function CameraService.GetFOV(self: any): number
	return resolveCamera(self).CameraFOV
end

--[=[
	Disconnects all input/simulation listeners owned by this OOP CameraObject.
	@param self any -- OOP CameraObject instance.
]=]
function CameraService.Destroy(self: any)
	const CamObj = resolveCamera(self)
	CamObj.Active = false
	disconnectAll(CamObj.ConnectionList)
end

ActiveCamera = CameraService.New(DEFAULT_CAMERA_CFRAME, DEFAULT_CAMERA_FOV)

if IS_CLIENT then
	RunService.RenderStepped:Connect(function()
		lockWorkspaceCamera(ActiveCamera)
	end)
end

return CameraService
