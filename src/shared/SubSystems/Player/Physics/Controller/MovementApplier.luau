-- cuida dos comandos de movimento e do pulo do jogador local

local replicatedstorage = game:GetService("ReplicatedStorage")
local userinputservice = game:GetService("UserInputService")

local movement = {}

local shared = replicatedstorage:WaitForChild("Shared")
local subsystems = shared:WaitForChild("SubSystems")
local camerastore = require(subsystems:WaitForChild("Camera"):WaitForChild("CameraStore"))

local wasdkeys = {
	[Enum.KeyCode.W] = "w",
	[Enum.KeyCode.A] = "a",
	[Enum.KeyCode.S] = "s",
	[Enum.KeyCode.D] = "d",
}

local currentinputs = {
	w = false,
	a = false,
	s = false,
	d = false,
}

local jumprequested = false
local spaceheld = false

movement.currentinputs = currentinputs

userinputservice.InputBegan:Connect(function(input, gameprocessed)
	if gameprocessed then
		return
	end

	local keyname = wasdkeys[input.KeyCode]
	if keyname then
		currentinputs[keyname] = true
	elseif input.KeyCode == Enum.KeyCode.Space and not spaceheld then
		spaceheld = true
		jumprequested = true
	end
end)

userinputservice.InputEnded:Connect(function(input)
	local keyname = wasdkeys[input.KeyCode]
	if keyname then
		currentinputs[keyname] = false
	elseif input.KeyCode == Enum.KeyCode.Space then
		spaceheld = false
	end
end)

function movement.consumejumprequest(): boolean
	local requested = jumprequested
	jumprequested = false
	return requested
end

function movement.step(): Vector3
	local forwardinput = (if currentinputs.w then 1 else 0) - (if currentinputs.s then 1 else 0)
	local rightinput = (if currentinputs.d then 1 else 0) - (if currentinputs.a then 1 else 0)

	local camlook = camerastore.GetCameraLook()
	local camright = camerastore.GetCameraRight()
	local flatforward = Vector3.new(camlook.X, 0, camlook.Z)
	local flatright = Vector3.new(camright.X, 0, camright.Z)

	if flatforward.Magnitude > 0 then
		flatforward = flatforward.Unit
	end

	if flatright.Magnitude > 0 then
		flatright = flatright.Unit
	end

	local movedirection = flatforward * forwardinput + flatright * rightinput
	if movedirection.Magnitude > 0 then
		movedirection = movedirection.Unit
	end

	return movedirection
end

return movement
