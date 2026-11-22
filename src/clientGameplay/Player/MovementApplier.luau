local Uis = game:GetService("UserInputService")

local Movement = {}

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

function Movement.Step(): Vector3
	local Camera = workspace.CurrentCamera
	if not Camera then
		return Vector3.zero
	end

	local ForwardInput = (if CurrentInputs.W then 1 else 0) - (if CurrentInputs.S then 1 else 0)
	local RightInput = (if CurrentInputs.D then 1 else 0) - (if CurrentInputs.A then 1 else 0)

	local CameraCframe = Camera.CFrame
	local FlatForward = Vector3.new(CameraCframe.LookVector.X, 0, CameraCframe.LookVector.Z)
	local FlatRight = Vector3.new(CameraCframe.RightVector.X, 0, CameraCframe.RightVector.Z)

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

	return MoveDir
end

return Movement
