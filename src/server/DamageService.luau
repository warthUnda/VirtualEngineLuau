-- server side damage
-- the client never tells us how much damage or who got hit, it only says
-- "i attacked in this direction" and we work out the rest ourselves

local Players = game:GetService("Players")

local DamageConfigs = require(game.ReplicatedStorage.Shared.Configs.DamageConfigs)
local Packets = require(game.ReplicatedStorage.Shared.Network.Packets)
local InputValidator = require(script.Parent.InputValidator)
local ValidationConfigs = require(script.Parent.ValidationConfigs)

local MaxHealth = DamageConfigs.MaxHealth
local AttackDamage = DamageConfigs.AttackDamage
local HeadshotMultiplier = DamageConfigs.HeadshotMultiplier
local AttackRange = DamageConfigs.AttackRange
local AttackCooldown = DamageConfigs.AttackCooldown
local CooldownTolerance = ValidationConfigs.CooldownTolerance

type PlayerState = {
	Health: number,
	LastAttack: number,
}

-- keyed by the Player itself so it lines up with PlayerRemoving
local States: { [Player]: PlayerState } = {}

local DamageService = {}

local function BroadcastHealth(Player: Player, Health: number)
	Packets.HealthChanged.sendToAll({
		UserId = Player.UserId,
		Health = math.ceil(Health), -- ceil so something with 0.4 hp left doesn't show as dead
	})
end

local function Kill(Player: Player)
	local Character = Player.Character
	local Humanoid = Character and Character:FindFirstChildOfClass("Humanoid")
	if Humanoid then
		Humanoid.Health = 0
	end
end

-- the one place health goes down. other systems (traps, falling, whatever) should call this too
-- Attacker isn't used yet but a kill feed / score is going to need it
function DamageService.ApplyDamage(Victim: Player, Amount: number, Attacker: Player?)
	local State = States[Victim]
	if not State or State.Health <= 0 then
		return
	end

	-- cheap guard, NaN or negative damage would heal people
	if Amount ~= Amount or Amount <= 0 then
		return
	end

	State.Health = math.max(0, State.Health - Amount)
	BroadcastHealth(Victim, State.Health)

	if State.Health <= 0 then
		Kill(Victim)
	end
end

local function HandleAttack(Data: any, Player: Player)
	-- cheapest check first, so a flood of packets doesn't cost us anything else
	if not InputValidator.CheckRate(Player, "Attack") then
		return
	end

	local State = States[Player]
	if not State or State.Health <= 0 then
		return
	end

	-- ByteNet should always give us a table, but we don't assume anything about the client
	if typeof(Data) ~= "table" then
		InputValidator.Strike(Player, "attack data wasn't a table")
		return
	end

	local Direction = InputValidator.GetValidDirection(Data.Direction)
	if not Direction then
		InputValidator.Strike(Player, "bad direction")
		return
	end

	-- cooldown is checked on the server, the client one is only there to save bandwidth
	-- this only logs, lag can make an honest player land here so it's not a strike
	local Now = os.clock()
	if Now - State.LastAttack < AttackCooldown - CooldownTolerance then
		InputValidator.Reject(Player, "attacked too fast")
		return
	end
	State.LastAttack = Now

	local Character = Player.Character
	local Head = Character and Character:FindFirstChild("Head") :: BasePart?
	if not Character or not Head then
		return
	end

	-- the origin is the attackers real head on the server, never something the client sent
	local Params = RaycastParams.new()
	Params.FilterType = Enum.RaycastFilterType.Exclude
	Params.FilterDescendantsInstances = { Character }

	local Result = workspace:Raycast(Head.Position, Direction * AttackRange, Params)
	if not Result then
		return
	end

	-- walls and other stuff get hit first and stop the ray, so no shooting through them
	local HitModel = Result.Instance:FindFirstAncestorWhichIsA("Model")
	local Victim = HitModel and Players:GetPlayerFromCharacter(HitModel)
	if not Victim then
		return
	end

	local Damage = AttackDamage
	if Result.Instance.Name == "Head" then
		Damage *= HeadshotMultiplier
	end

	DamageService.ApplyDamage(Victim, Damage, Player)
end

local function OnCharacterAdded(Player: Player, Character: Model)
	local State = States[Player]
	if not State then
		return
	end

	-- fresh life, fresh health
	State.Health = MaxHealth
	BroadcastHealth(Player, State.Health)

	local Humanoid = Character:WaitForChild("Humanoid", 10) :: Humanoid?
	if not Humanoid then
		return
	end

	Humanoid.Died:Connect(function()
		-- covers dying from things that aren't us too (void, reset button)
		local CurrentState = States[Player]
		if CurrentState and Player.Character == Character then
			CurrentState.Health = 0
			BroadcastHealth(Player, 0)
		end
	end)
end

local function OnPlayerAdded(Player: Player)
	States[Player] = {
		Health = MaxHealth,
		LastAttack = 0,
	}

	Player.CharacterAdded:Connect(function(Character)
		OnCharacterAdded(Player, Character)
	end)

	-- the character can already exist by the time we get here
	if Player.Character then
		task.spawn(OnCharacterAdded, Player, Player.Character)
	end
end

function DamageService.Start()
	Packets.Attack.listen(HandleAttack)

	Players.PlayerAdded:Connect(OnPlayerAdded)
	Players.PlayerRemoving:Connect(function(Player)
		States[Player] = nil
	end)

	-- anyone who joined before Start ran
	for _, Player in Players:GetPlayers() do
		OnPlayerAdded(Player)
	end
end

return DamageService