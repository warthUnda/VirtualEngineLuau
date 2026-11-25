local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Uis = game:GetService("UserInputService")

local Movement = {}

local SharedFolder = ReplicatedStorage:WaitForChild("Shared")
local SystemsFolder = SharedFolder:WaitForChild("Systems")
local SubSystemsFolder = SharedFolder:WaitForChild("SubSystems")
local Bvh = require(SystemsFolder:WaitForChild("Bvh"))
local CameraStore = require(SubSystemsFolder:WaitForChild("Camera"):WaitForChild("CameraStore"))

local GROUND_CHECK_DISTANCE = 3
local GROUND_CHECK_DIRECTION = Vector3.new(0, -1, 0)

local WASD_KEYS: { [Enum.KeyCode]: string } = {
	[Enum.KeyCode.W] = "W",
	[Enum.KeyCode.A] = "A",
	[Enum.KeyCode.S] = "S",
	[Enum.KeyCode.D] = "D",
}

local CurrentInputs = {
	W = false,
	A = false,
	S = false,
	D = false,
}

Movement.CurrentInputs = CurrentInputs

Uis.InputBegan:Connect(function(input: InputObject, gameProcessed: boolean)
	if gameProcessed then
		return
	end

	local keyName = WASD_KEYS[input.KeyCode]
	if keyName then
		CurrentInputs[keyName] = true
	end
end)

Uis.InputEnded:Connect(function(input: InputObject)
	local keyName = WASD_KEYS[input.KeyCode]
	if keyName then
		CurrentInputs[keyName] = false
	end
end)

function Movement.Step(PlayerPosition: Vector3?, BvhRoot: Bvh.Node?): (Vector3, number)
	local UpOffset = 0
	if PlayerPosition and BvhRoot then
		local Hit, Distance = Bvh.raycast(BvhRoot, PlayerPosition, GROUND_CHECK_DIRECTION, GROUND_CHECK_DISTANCE)
		if Hit and Distance then
			UpOffset = GROUND_CHECK_DISTANCE - Distance
		end
	end

	local ForwardInput = (if CurrentInputs.W then 1 else 0) - (if CurrentInputs.S then 1 else 0)
	local RightInput = (if CurrentInputs.D then 1 else 0) - (if CurrentInputs.A then 1 else 0)

	local CamLook = CameraStore.GetCameraLook()
	local CamRight = CameraStore.GetCameraRight()
	local FlatForward = Vector3.new(CamLook.X, 0, CamLook.Z)
	local FlatRight = Vector3.new(CamRight.X, 0, CamRight.Z)

	-- if the camera is looking mathematically up or down completely, avoid division by zero of course
	if FlatForward.Magnitude > 0 then
		FlatForward = FlatForward.Unit
	end

	if FlatRight.Magnitude > 0 then
		FlatRight = FlatRight.Unit
	end

	local MoveDir = FlatForward * ForwardInput + FlatRight * RightInput
	if MoveDir.Magnitude > 0 then
		MoveDir = MoveDir.Unit
	end

	return MoveDir, UpOffset
end

return Movement
