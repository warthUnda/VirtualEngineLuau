--!strict
--!optimize 2

--[=[
	@class CameraFacade
	Gameplay-facing facade unifying `CameraService` and `CameraStore` for camera
	creation, active camera management, view/host configuration, and basis queries.
]=]

-- Services --
const Players = game:GetService("Players") :: Players
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const ClientFolder = (Players.LocalPlayer :: Player):WaitForChild("PlayerScripts"):WaitForChild("Client")
const CameraFolder = ClientFolder:WaitForChild("SubSystems"):WaitForChild("Camera")
const SharedGameplay = ReplicatedStorage:WaitForChild("SharedGameplay")

-- Libraries --
const CameraConfig = require(SharedGameplay:WaitForChild("Configs"):WaitForChild("CameraConfig"))
const CameraService = require(CameraFolder:WaitForChild("CameraService"))
const CameraStore = require(CameraFolder:WaitForChild("CameraStore"))

export type CameraObject = CameraService.CameraObject

-- Tables --
-- the config table is the facade: assign its variables from a script, then call Apply()
local Camera = CameraConfig

-- Functions --

-- ============================================================================
-- 1. CONSTRUCTOR & ACTIVE CAMERA SINGLETON
-- ============================================================================

--[=[
	Constructs a new OOP `CameraObject`.

	@param InitialCFrame CFrame? -- Optional initial world CFrame.
	@param InitialFOV number? -- Optional initial vertical FOV in degrees.
	@return CameraObject -- Newly constructed camera instance.
]=]
function Camera.New(InitialCFrame: CFrame?, InitialFOV: number?): CameraObject
	return CameraService.New(InitialCFrame, InitialFOV)
end

--[=[
	Returns the active singleton `CameraObject`.

	@return CameraObject -- Active camera instance.
]=]
function Camera.GetActiveCamera(): CameraObject
	return CameraService.GetActiveCamera()
end

--[=[
	Replaces the active singleton `CameraObject`.

	@param NewCamera CameraObject -- Target camera to make active.
]=]
function Camera.SetActiveCamera(NewCamera: CameraObject)
	CameraService.SetActiveCamera(NewCamera)
end

-- ============================================================================
-- 2. CAMERA CONFIGURATION & FRAME STEP
-- ============================================================================

--[=[
	Updates `TargetCamera`'s world CFrame (defaults to active camera).

	@param NewCFrame CFrame -- Target world-space camera CFrame.
	@param TargetCamera CameraObject? -- Optional camera instance override.
]=]
function Camera.SetCFrame(NewCFrame: CFrame, TargetCamera: CameraObject?)
	const Cam = TargetCamera or CameraService.GetActiveCamera()
	Cam:SetCFrame(NewCFrame)
end

--[=[
	Returns `TargetCamera`'s current world CFrame (defaults to active camera).

	@param TargetCamera CameraObject? -- Optional camera instance override.
	@return CFrame -- Current camera CFrame.
]=]
function Camera.GetCFrame(TargetCamera: CameraObject?): CFrame
	const Cam = TargetCamera or CameraService.GetActiveCamera()
	return Cam:GetCFrame()
end

--[=[
	Sets `TargetCamera`'s vertical field of view in degrees (defaults to active camera).

	@param Value number -- Target FOV in degrees (`> 0`).
	@param TargetCamera CameraObject? -- Optional camera instance override.
]=]
function Camera.SetFOV(Value: number, TargetCamera: CameraObject?)
	const Cam = TargetCamera or CameraService.GetActiveCamera()
	Cam:ChangeFOV(Value)
end

--[=[
	Returns `TargetCamera`'s vertical field of view in degrees (defaults to active camera).

	@param TargetCamera CameraObject? -- Optional camera instance override.
	@return number -- Vertical FOV in degrees.
]=]
function Camera.GetFOV(TargetCamera: CameraObject?): number
	const Cam = TargetCamera or CameraService.GetActiveCamera()
	return Cam:GetFOV()
end

--[=[
	Sets `TargetCamera`'s view mode (`"FirstPerson"` or `"Default"`).

	@param ViewType string? -- View mode identifier.
	@param TargetCamera CameraObject? -- Optional camera instance override.
]=]
function Camera.SetView(ViewType: string?, TargetCamera: CameraObject?)
	const Cam = TargetCamera or CameraService.GetActiveCamera()
	Cam:SetCameraView(ViewType)
end

--[=[
	Redirects camera focus onto `NewHost`, or resets to simulated player position when `nil`.

	@param NewHost BasePart? -- Optional focus BasePart.
	@param TargetCamera CameraObject? -- Optional camera instance override.
]=]
function Camera.SetHost(NewHost: BasePart?, TargetCamera: CameraObject?)
	const Cam = TargetCamera or CameraService.GetActiveCamera()
	Cam:SetCameraHost(NewHost)
end

--[=[
	Sets desktop mouse look sensitivity multiplier (`> 0`).

	@param Value number -- Sensitivity multiplier.
]=]
function Camera.SetSensitivity(Value: number)
	CameraService:ChangeSensitivity(Value)
end

--[=[
	Advances mouse look and eye smoothing for `TargetCamera` (defaults to active camera).

	@param Dt number? -- Frame delta time in seconds.
	@param TargetCamera CameraObject? -- Optional camera instance override.
]=]
function Camera.Step(Dt: number?, TargetCamera: CameraObject?)
	const Cam = TargetCamera or CameraService.GetActiveCamera()
	Cam:Step(Dt)
end

-- ============================================================================
-- 3. ACTIVE CAMERA BASIS ACCESSORS
-- ============================================================================

--[=[
	Returns the active camera's world-space position.

	@return Vector3 -- World camera position.
]=]
function Camera.GetPosition(): Vector3
	return CameraStore.GetCameraPosition()
end

--[=[
	Returns the active camera's forward `LookVector`.

	@return Vector3 -- Unit look direction.
]=]
function Camera.GetLookVector(): Vector3
	return CameraStore.GetCameraLook()
end

--[=[
	Returns the active camera's `RightVector`.

	@return Vector3 -- Unit right direction.
]=]
function Camera.GetRightVector(): Vector3
	return CameraStore.GetCameraRight()
end

--[=[
	Returns the active camera's `UpVector`.

	@return Vector3 -- Unit up direction.
]=]
function Camera.GetUpVector(): Vector3
	return CameraStore.GetCameraUp()
end

--[=[
	Returns the active camera's `(Yaw, Pitch)` rotation in radians.

	@return Vector2 -- Camera Euler rotation.
]=]
function Camera.GetRotation(): Vector2
	return CameraService.GetActiveCamera().CameraRotation
end

--[=[
	Returns whether mouse lock is currently active on the active camera.

	@return boolean -- True when mouse lock is enabled.
]=]
function Camera.IsMouseLocked(): boolean
	return CameraService.GetActiveCamera().LockMouse
end

--[=[
	Applies the current `DefaultCameraFOV` to the active camera. Eye offset, smoothing delta and look
	sensitivity are read by the camera every step.
]=]
function Camera.Apply()
	CameraService.GetActiveCamera():ChangeFOV(CameraConfig.DefaultCameraFOV)
end
return Camera
