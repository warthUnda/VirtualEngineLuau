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
const ConfigsFolder = SharedFolder:WaitForChild("Configs")
const SubSystemsFolder = SharedFolder:WaitForChild("SubSystems")

-- Libraries --
const CameraConfig = require(ConfigsFolder:WaitForChild("CameraConfig"))
const CameraHelper = require(script.Parent.CameraHelper)

-- Configs --
const PARK_POSITION = CameraConfig.ScriptableCameraParkPosition :: Vector3
const FIXED_POSITION = CameraConfig.CameraFixedPosition :: Vector3
const DEFAULT_CAMERA_CFRAME = CameraConfig.DefaultCameraCFrame :: CFrame
const DEFAULT_CAMERA_FOV = CameraConfig.DefaultCameraFOV :: number
const DEFAULT_CAMERA_VIEW = CameraConfig.DefaultCameraView :: string
const MAX_PITCH_RAD = math.rad(CameraConfig.CameraMaxVerticalAngle :: number) :: number
const PLAYER_EYE_OFFSET = CameraConfig.CameraPlayerEyeOffset :: number
const EYE_OFFSET_VEC = Vector3.new(0, PLAYER_EYE_OFFSET, 0) :: Vector3
const MOUSE_UNLOCK_KEY = CameraConfig.CameraMouseUnlockKey :: Enum.KeyCode
const LOOK_SENSITIVITY = CameraConfig.CameraLookSensitivity :: number
const STEP_SMOOTHING = CameraConfig.CameraStepSmoothing :: number
const STEP_SMOOTHING_MAX_DELTA = CameraConfig.CameraStepSmoothingMaxDelta :: number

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
	Step: (self: CameraObject, Dt: number?) -> (),
	Destroy: (self: CameraObject) -> (),
}

type PlayerModule = { GetData: () -> { Position: Vector3, Grounded: boolean } }

-- Variables --
local ActiveCamera: CameraObject = nil :: any
local CachedPlayerModule: PlayerModule? = nil
local LastMousePosition: Vector2? = nil
local SmoothedEyeY: number? = nil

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

local function syncMouseLock(CamObj: CameraObject)
	if not IS_CLIENT or not CamObj or not CamObj.Active or CamObj.CameraView == "Default" then
		return
	end
	if UserInputService:GetFocusedTextBox() ~= nil then
		if UserInputService.MouseBehavior ~= Enum.MouseBehavior.Default then
			UserInputService.MouseBehavior = Enum.MouseBehavior.Default
		end
		if not UserInputService.MouseIconEnabled then
			UserInputService.MouseIconEnabled = true
		end
		return
	end

	if CamObj.LockMouse then
		if UserInputService.MouseBehavior ~= Enum.MouseBehavior.LockCenter then
			UserInputService.MouseBehavior = Enum.MouseBehavior.LockCenter
		end
		if UserInputService.MouseIconEnabled then
			UserInputService.MouseIconEnabled = false
		end
	elseif UserInputService:IsMouseButtonPressed(Enum.UserInputType.MouseButton2) then
		if UserInputService.MouseBehavior ~= Enum.MouseBehavior.LockCurrentPosition then
			UserInputService.MouseBehavior = Enum.MouseBehavior.LockCurrentPosition
		end
		if UserInputService.MouseIconEnabled then
			UserInputService.MouseIconEnabled = false
		end
	else
		if UserInputService.MouseBehavior ~= Enum.MouseBehavior.Default then
			UserInputService.MouseBehavior = Enum.MouseBehavior.Default
		end
		if not UserInputService.MouseIconEnabled then
			UserInputService.MouseIconEnabled = true
		end
	end
end

local function updateMouseLook(CamObj: CameraObject)
	if not IS_CLIENT or not CamObj.Active or CamObj.CameraView == "Default" then
		LastMousePosition = nil
		return
	end

	syncMouseLock(CamObj)

	if UserInputService:GetFocusedTextBox() ~= nil then
		LastMousePosition = nil
		return
	end

	const RightHold = (CamObj.LockMouse or UserInputService:IsMouseButtonPressed(Enum.UserInputType.MouseButton2)) :: boolean
	local MouseDelta = UserInputService:GetMouseDelta()
	if UserInputService.MouseBehavior == Enum.MouseBehavior.Default then
		const CurrentPos = UserInputService:GetMouseLocation()
		if LastMousePosition and RightHold and MouseDelta.Magnitude == 0 then
			MouseDelta = CurrentPos - LastMousePosition
		end
		LastMousePosition = CurrentPos
	else
		LastMousePosition = nil
	end

	if RightHold and (MouseDelta.X ~= 0 or MouseDelta.Y ~= 0) then
		CamObj.CameraRotation = CameraHelper.ComputeLookRotation(
			CamObj.CameraRotation,
			Vector3.new(MouseDelta.X, MouseDelta.Y, 0),
			MAX_PITCH_RAD,
			LOOK_SENSITIVITY
		)
	end
end

-- eases the eye height after a step up/down so stairs and ledges don't pop the view
-- falling, teleports and big jumps snap right away
local function smoothEyeHeight(TargetY: number, Grounded: boolean, Dt: number?): number
	const Current = SmoothedEyeY
	if
		Current == nil
		or Dt == nil
		or STEP_SMOOTHING <= 0
		or not Grounded
		or math.abs(TargetY - Current) > STEP_SMOOTHING_MAX_DELTA
	then
		SmoothedEyeY = TargetY
		return TargetY
	end

	-- frame rate independent ease
	const Alpha = 1 - math.exp(-STEP_SMOOTHING * Dt)
	const NewY = Current + (TargetY - Current) * Alpha
	SmoothedEyeY = NewY
	return NewY
end

local function stepCameraTransform(CamObj: CameraObject, Dt: number?)
	if not CamObj.Active then
		return
	end
	if not CachedPlayerModule then
		const ResolvedPlayer: any = require(SubSystemsFolder:WaitForChild("Player"))
		CachedPlayerModule = ResolvedPlayer
	end
	const PlayerMod = CachedPlayerModule :: PlayerModule
	const CustomHost = CamObj.Host :: BasePart?

	local EyePos: Vector3
	if CustomHost and CustomHost.Parent then
		SmoothedEyeY = nil
		EyePos = CustomHost.Position
	else
		const Data = PlayerMod.GetData()
		const Target = Data.Position + EYE_OFFSET_VEC
		EyePos = Vector3.new(Target.X, smoothEyeHeight(Target.Y, Data.Grounded, Dt), Target.Z)
	end

	const Rot = CamObj.CameraRotation :: Vector2
	CamObj.CameraCFrame = CFrame.new(EyePos) * CFrame.fromEulerAnglesYXZ(Rot.Y, Rot.X, 0)
end

local function bindCameraInputs(CamObj: CameraObject)
	if not IS_CLIENT then
		return
	end

	-- the camera position is updated in Step (after the player moved), no second update here
	table.insert(CamObj.ConnectionList, UserInputService.InputBegan:Connect(function(Input: InputObject, GameProcessed: boolean)
		if GameProcessed or Input.KeyCode ~= MOUSE_UNLOCK_KEY then
			return
		end
		CamObj.LockMouse = not CamObj.LockMouse
		LastMousePosition = nil
		syncMouseLock(CamObj)
	end))
end

local function lockWorkspaceCamera(CamObj: CameraObject)
	if not IS_CLIENT or not CamObj or not CamObj.Active or CamObj.CameraView == "Default" then
		return
	end
	syncMouseLock(CamObj)
	const ActiveWorkspaceCam = workspace.CurrentCamera
	if not ActiveWorkspaceCam then
		return
	end
	if ActiveWorkspaceCam.CameraType ~= Enum.CameraType.Scriptable then
		ActiveWorkspaceCam.CameraType = Enum.CameraType.Scriptable
	end
	if ActiveWorkspaceCam.FieldOfView ~= CamObj.CameraFOV then
		ActiveWorkspaceCam.FieldOfView = CamObj.CameraFOV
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
		CameraView = DEFAULT_CAMERA_VIEW,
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
	const ResolvedView = ViewType or DEFAULT_CAMERA_VIEW
	CamObj.CameraView = ResolvedView
	LastMousePosition = nil
	SmoothedEyeY = nil
	disconnectAll(CamObj.ConnectionList)

	if ResolvedView == "Default" then
		CamObj.LockMouse = false
		CamObj.CameraType = Enum.CameraType.Custom
		if IS_CLIENT then
			const ActiveWorkspaceCam = workspace.CurrentCamera
			if ActiveWorkspaceCam then
				ActiveWorkspaceCam.CameraType = Enum.CameraType.Custom
			end
			UserInputService.MouseBehavior = Enum.MouseBehavior.Default
			UserInputService.MouseIconEnabled = true
		end
		return
	end

	CamObj.LockMouse = true
	CamObj.CameraType = Enum.CameraType.Scriptable
	CamObj.CameraSubject = nil
	if IS_CLIENT then
		const ActiveWorkspaceCam = workspace.CurrentCamera
		if ActiveWorkspaceCam then
			ActiveWorkspaceCam.CameraType = Enum.CameraType.Scriptable
			ActiveWorkspaceCam.CameraSubject = nil
			ActiveWorkspaceCam.CFrame = CFrame.new(PARK_POSITION)
		end
		UserInputService.MouseBehavior = Enum.MouseBehavior.LockCenter
		UserInputService.MouseIconEnabled = false
	end
	stepCameraTransform(CamObj, nil)
	bindCameraInputs(CamObj)
end

--[=[
	Redirects camera focus to an explicit BasePart or resets to the simulated player position when nil.
	@param self any -- OOP CameraObject or CameraService facade.
	@param NewHost BasePart? -- Target focus part, or nil to follow Player position.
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
	Synchronizes the target camera's CFrame from its current host or player position and look rotation.
	Call once per frame AFTER the player has moved. Pass the frame's dt so step smoothing works.
	@param self any -- OOP CameraObject or CameraService facade.
	@param Dt number? -- Frame delta time in seconds. Without it the camera snaps with no smoothing.
]=]
function CameraService.Step(self: any, Dt: number?)
	const CamObj = resolveCamera(self)
	updateMouseLook(CamObj)
	stepCameraTransform(CamObj, Dt)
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
	RunService:BindToRenderStep("VirtualEngineCameraLock", Enum.RenderPriority.Camera.Value + 1, function()
		lockWorkspaceCamera(ActiveCamera)
	end)
end

return CameraService