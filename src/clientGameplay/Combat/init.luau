--!strict
--!optimize 2

--[=[
	@class Combat
	Client combat input controller: dispatches local OOP raycast attacks against
	enemies using the `Player` OOP object and relays network packets when enabled.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage
const UserInputService = game:GetService("UserInputService") :: UserInputService

-- Static References --
const SharedGameplay = ReplicatedStorage:WaitForChild("SharedGameplay")
const ClientGameplay = script.Parent

-- Libraries --
const Replication = require(SharedGameplay:WaitForChild("Systems"):WaitForChild("Replication"))
const Camera = require(ClientGameplay:WaitForChild("SubSystems"):WaitForChild("Camera"))
const DamageConfigs = require(SharedGameplay:WaitForChild("Configs"):WaitForChild("DamageConfigs"))
const Packets = require(SharedGameplay:WaitForChild("Network"):WaitForChild("Packets"))
const GoodSignal = require(ReplicatedStorage:WaitForChild("Packages"):WaitForChild("GoodSignal"))

-- Configs --
const ATTACK_COOLDOWN = DamageConfigs.AttackCooldown :: number
const MAX_HEALTH = DamageConfigs.MaxHealth :: number
const REPLICATION_ENABLED = Replication.IsEnabled() :: boolean

export type AttackCallback = (AimDirection: Vector3) -> ()

-- Variables --
local LastSent = 0 :: number
local Initialized = false :: boolean
local LocalAttackHandler: AttackCallback? = nil
local BoundPlayer: any? = nil

-- Tables --
const HealthByUserId = {} :: { [number]: number }
local Combat = {}

Combat.HealthChanged = GoodSignal.new()

-- Functions --

-- ============================================================================
-- 1. HEALTH & ATTACK API
-- ============================================================================

--[=[
	Returns the latest known health for `UserId`, defaulting to `DamageConfigs.MaxHealth`.

	@param UserId number -- Player UserId.
	@return number -- Known health.
]=]
function Combat.GetHealth(UserId: number): number
	return HealthByUserId[UserId] or MAX_HEALTH
end

--[=[
	Triggers an attack along the active camera look direction if the local cooldown has elapsed.
]=]
function Combat.Attack()
	if BoundPlayer and type(BoundPlayer.IsAlive) == "function" and not BoundPlayer:IsAlive() then
		return
	end

	const Now = os.clock() :: number
	if Now - LastSent < ATTACK_COOLDOWN then
		return
	end
	LastSent = Now

	const LookVector = Camera.GetLookVector()
	if LocalAttackHandler then
		LocalAttackHandler(LookVector)
	end

	if REPLICATION_ENABLED then
		Packets.Attack.send({ Direction = LookVector })
	end
end

--[=[
	Initializes client combat input bindings and optional local OOP attack handler.

	@param PlayerObj any? -- Optional local `Player` OOP object.
	@param OnAttack AttackCallback? -- Optional callback invoked with camera aim direction.
]=]
function Combat.Initialize(PlayerObj: any?, OnAttack: AttackCallback?)
	if PlayerObj ~= nil then
		BoundPlayer = PlayerObj
	end
	if OnAttack ~= nil then
		LocalAttackHandler = OnAttack
	end

	if Initialized then
		return
	end
	Initialized = true

	Packets.HealthChanged.listen(function(Data: { UserId: number, Health: number })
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

	if REPLICATION_ENABLED then
		Packets.RequestHealth.send()
	end
end

return Combat
