-- combat module
-- sends attacks to the server and keeps track of the health the server tells us about

local UserInputService = game:GetService("UserInputService")

local DamageConfigs = require(game.ReplicatedStorage.Shared.Configs.DamageConfigs)
local Packets = require(game.ReplicatedStorage.Shared.Network.Packets)
local GoodSignal = require(game.ReplicatedStorage.Packages.GoodSignal)

local Combat = {}

-- fires (UserId, Health) whenever the server says someones health changed
Combat.HealthChanged = GoodSignal.new()

local HealthByUserId: { [number]: number } = {}
local LastSent = 0
local Initialized = false

-- we only hear about a player when their health changes, so unknown = nobody hurt them yet
function Combat.GetHealth(UserId: number): number
	return HealthByUserId[UserId] or DamageConfigs.MaxHealth
end

function Combat.Attack()
	local Camera = workspace.CurrentCamera
	if not Camera then
		return
	end

	-- this cooldown is just to not spam the network, the server has its own and doesnt trust this one
	local Now = os.clock()
	if Now - LastSent < DamageConfigs.AttackCooldown then
		return
	end
	LastSent = Now

	Packets.Attack.send({ Direction = Camera.CFrame.LookVector })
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
end

return Combat