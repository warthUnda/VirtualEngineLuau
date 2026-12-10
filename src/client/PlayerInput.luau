--!strict
--!native
--!optimize 2

--[=[
	@class PlayerInput
	Client-exclusive WASD and Space keyboard controller computing camera-relative
	horizontal movement vectors and single-edge jump requests.
]=]

-- Services --
const UserInputService = game:GetService("UserInputService") :: UserInputService

-- Libraries --
const CameraStore = require(script.Parent:WaitForChild("SubSystems"):WaitForChild("Camera"):WaitForChild("CameraStore"))

-- Variables --
local JumpRequested = false :: boolean
local SpaceHeld = false :: boolean

-- Tables --
const WasdKeys: { [Enum.KeyCode]: string } = {
	[Enum.KeyCode.W] = "w",
	[Enum.KeyCode.A] = "a",
	[Enum.KeyCode.S] = "s",
	[Enum.KeyCode.D] = "d",
}

const CurrentInputs: { [string]: boolean } = {
	w = false,
	a = false,
	s = false,
	d = false,
}

local PlayerInput = {
	currentinputs = CurrentInputs,
}

-- Functions --
UserInputService.InputBegan:Connect(function(Input: InputObject, GameProcessed: boolean)
	if GameProcessed then
		return
	end

	const KeyName = WasdKeys[Input.KeyCode]
	if KeyName then
		CurrentInputs[KeyName] = true
	elseif Input.KeyCode == Enum.KeyCode.Space and not SpaceHeld then
		SpaceHeld = true
		JumpRequested = true
	end
end)

UserInputService.InputEnded:Connect(function(Input: InputObject)
	const KeyName = WasdKeys[Input.KeyCode]
	if KeyName then
		CurrentInputs[KeyName] = false
	elseif Input.KeyCode == Enum.KeyCode.Space then
		SpaceHeld = false
	end
end)

--[=[
	Consumes and resets any queued local Spacebar jump request.

	@return boolean -- `true` when a jump was requested since the last call.
]=]
function PlayerInput.consumejumprequest(): boolean
	const Requested = JumpRequested :: boolean
	JumpRequested = false
	return Requested
end

--[=[
	Computes the normalized camera-relative horizontal WASD movement vector.

	@return Vector3 -- Unit horizontal movement direction, or `Vector3.zero`.
]=]
function PlayerInput.step(): Vector3
	const ForwardInput = (if CurrentInputs.w then 1 else 0) - (if CurrentInputs.s then 1 else 0) :: number
	const RightInput = (if CurrentInputs.d then 1 else 0) - (if CurrentInputs.a then 1 else 0) :: number

	const CamLook = CameraStore.GetCameraLook()
	const CamRight = CameraStore.GetCameraRight()
	local FlatForward = Vector3.new(CamLook.X, 0, CamLook.Z)
	local FlatRight = Vector3.new(CamRight.X, 0, CamRight.Z)

	if FlatForward.Magnitude > 0 then
		FlatForward = FlatForward.Unit
	end

	if FlatRight.Magnitude > 0 then
		FlatRight = FlatRight.Unit
	end

	const MoveDirection = FlatForward * ForwardInput + FlatRight * RightInput
	if MoveDirection.Magnitude > 0 then
		return MoveDirection.Unit
	end

	return MoveDirection
end

return PlayerInput
