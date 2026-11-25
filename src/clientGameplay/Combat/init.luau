-- combat
-- sends attacks to the server and keeps the health the server tells us about

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local UserInputService = game:GetService("UserInputService")

local SharedGameplay = ReplicatedStorage:WaitForChild("SharedGameplay")
local CameraStore = require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("SubSystems"):WaitForChild("Camera"):WaitForChild("CameraStore"))
local DamageConfigs = require(SharedGameplay:WaitForChild("Configs"):WaitForChild("DamageConfigs"))
local Packets = require(SharedGameplay:WaitForChild("Network"):WaitForChild("Packets"))
local GoodSignal = require(ReplicatedStorage:WaitForChild("Packages"):WaitForChild("GoodSignal"))

local Combat = {}

-- fires (UserId, Health) when the server says someones health changed
Combat.HealthChanged = GoodSignal.new()

local HealthByUserId: { [number]: number } = {}
local LastSent = 0
local Initialized = false

-- unknown = server hasn't told us yet, so full health
function Combat.GetHealth(UserId: number): number
	return HealthByUserId[UserId] or DamageConfigs.MaxHealth
end

function Combat.Attack()
	local LookVector = CameraStore.GetCameraLook()

	-- this cooldown only saves bandwidth, the server has its own and doesn't trust this one
	local Now = os.clock()
	if Now - LastSent < DamageConfigs.AttackCooldown then
		return
	end
	LastSent = Now

	Packets.Attack.send({ Direction = LookVector })
end

function Combat.Initialize()
	if Initialized then
		return
	end
	Initialized = true

	Packets.HealthChanged.listen(function(Data)
		HealthByUserId[Data.UserId] = Data.Health
		Combat.HealthChanged:Fire(Data.UserId, Data.Health)
	end)

	UserInputService.InputBegan:Connect(function(Input: InputObject, GameProcessed: boolean)
		if GameProcessed then
			return
		end

		if Input.UserInputType == Enum.UserInputType.MouseButton1 then
			Combat.Attack()
		end
	end)

	-- ask for everyones health, has to be after the listener above
	-- or the answer could come in before we're listening
	Packets.RequestHealth.send()
end

return Combat