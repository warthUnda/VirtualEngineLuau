-- server side damage
-- the client only says "i attacked in this direction"
-- who got hit and how much is all worked out here

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

local SharedGameplay = ReplicatedStorage:WaitForChild("SharedGameplay")
local ServerFolder = ServerScriptService:WaitForChild("Server")

local DamageConfigs = require(SharedGameplay:WaitForChild("Configs"):WaitForChild("DamageConfigs"))
local Packets = require(SharedGameplay:WaitForChild("Network"):WaitForChild("Packets"))
local InputValidator = require(ServerFolder:WaitForChild("InputValidator"))
local ValidationConfigs = require(ServerFolder:WaitForChild("ValidationConfigs"))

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

-- keyed by the Player so it matches PlayerRemoving
local States: { [Player]: PlayerState } = {}

local DamageService = {}

-- ceil so 0.4 hp left doesn't look dead
local function MakeHealthPacket(Player: Player, Health: number)
	return {
		UserId = Player.UserId,
		Health = math.ceil(Health),
	}
end

local function BroadcastHealth(Player: Player, Health: number)
	Packets.HealthChanged.sendToAll(MakeHealthPacket(Player, Health))
end

local function Kill(Player: Player)
	local Character = Player.Character
	local Humanoid = Character and Character:FindFirstChildOfClass("Humanoid")
	if Humanoid then
		Humanoid.Health = 0
	end
end

-- health only goes down through here, traps / fall damage / whatever should call this too
-- Attacker isn't used yet, a kill feed will need it
function DamageService.ApplyDamage(Victim: Player, Amount: number, Attacker: Player?)
	local State = States[Victim]
	if not State or State.Health <= 0 then
		return
	end

	-- nan or negative would heal people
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
	-- rate limit first, it's the cheapest check
	if not InputValidator.CheckRate(Player, "Attack") then
		return
	end

	local State = States[Player]
	if not State or State.Health <= 0 then
		return
	end

	if typeof(Data) ~= "table" then
		InputValidator.Strike(Player, "attack data wasn't a table")
		return
	end

	local Direction = InputValidator.GetValidDirection(Data.Direction)
	if not Direction then
		InputValidator.Strike(Player, "bad direction")
		return
	end

	-- server side cooldown, the client one just saves bandwidth
	-- no strike here, lag can make honest players land on this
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

	-- ray starts at the attackers real head, never something the client sent
	local Params = RaycastParams.new()
	Params.FilterType = Enum.RaycastFilterType.Exclude
	Params.FilterDescendantsInstances = { Character }

	local Result = workspace:Raycast(Head.Position, Direction * AttackRange, Params)
	if not Result then
		return
	end

	-- walls get hit first so no shooting through them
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

-- new client asks for everyones health, we only answer that client
-- this is what fixes late joiners seeing everyone at full hp
local function HandleHealthRequest(_: any, Player: Player)
	if not InputValidator.CheckRate(Player, "RequestHealth") then
		return
	end

	for OtherPlayer, State in States do
		Packets.HealthChanged.sendTo(MakeHealthPacket(OtherPlayer, State.Health), Player)
	end
end

local function OnCharacterAdded(Player: Player, Character: Model)
	local State = States[Player]
	if not State then
		return
	end

	-- new life, full health
	State.Health = MaxHealth
	BroadcastHealth(Player, State.Health)

	local Humanoid = Character:WaitForChild("Humanoid", 10) :: Humanoid?
	if not Humanoid then
		return
	end

	Humanoid.Died:Connect(function()
		-- also catches deaths we didn't cause (void, reset button)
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

	-- character might already be there
	if Player.Character then
		task.spawn(OnCharacterAdded, Player, Player.Character)
	end
end

function DamageService.Start()
	Packets.Attack.listen(HandleAttack)
	Packets.RequestHealth.listen(HandleHealthRequest)

	Players.PlayerAdded:Connect(OnPlayerAdded)
	Players.PlayerRemoving:Connect(function(Player)
		States[Player] = nil
	end)

	-- players that joined before Start ran
	for _, Player in Players:GetPlayers() do
		OnPlayerAdded(Player)
	end
end

return DamageService