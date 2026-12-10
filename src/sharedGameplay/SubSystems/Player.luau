--!strict
--!native
--!optimize 2

--[=[
	@class PlayerFacade
	Gameplay-facing facade unifying the shared OOP `Player` simulation/collision controller,
	`PlayerCombatHelper` health sanitization, and multiplayer `PlayerService` ECS/OopLinker bindings.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const SystemsFolder = SharedFolder:WaitForChild("Systems")
const PlayerFolder = SharedFolder:WaitForChild("SubSystems"):WaitForChild("Player")

-- Libraries --
const GameplayConfigs = ReplicatedStorage:WaitForChild("SharedGameplay"):WaitForChild("Configs")
const PlayerConfig = require(GameplayConfigs:WaitForChild("PlayerConfig"))
const _PlayerPhysicsConfig = require(GameplayConfigs:WaitForChild("PlayerPhysics"))
const Collision = require(PlayerFolder:WaitForChild("Collision"))
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const BvhSystem = require(SystemsFolder:WaitForChild("Bvh"))
const HashGridSystem = require(SystemsFolder:WaitForChild("HashGrid"))
const PlayerSystem = require(PlayerFolder)
const PlayerService = require(PlayerFolder:WaitForChild("PlayerService"))
const PlayerCombatHelper = require(PlayerFolder:WaitForChild("PlayerCombatHelper"))

export type Player = PlayerSystem.Player
export type PlayerData = PlayerSystem.PlayerData
export type PlayerRecord = PlayerService.PlayerRecord
export type RegistryEntry = PlayerService.RegistryEntry

-- Tables --
local Player = PlayerConfig
Player.HealthChanged = PlayerSystem.HealthChanged

-- Functions --

-- ============================================================================
-- 1. SHARED OOP PLAYER LIFECYCLE
-- ============================================================================

--[=[
	Constructs a new OOP `Player` instance. Pass `Isolated = true` in tests to
	allocate private state instead of the shared singleton.

	@param Isolated boolean? -- When true, isolates state from live gameplay.
	@return Player -- Constructed `Player` OOP object.
]=]
function Player.New(Isolated: boolean?): Player
	return PlayerSystem.new(Isolated)
end

--[=[
	Returns the shared live `PlayerData` state table.

	@return PlayerData -- Live player simulation state.
]=]
function Player.GetData(): PlayerData
	return PlayerSystem.GetData()
end

--[=[
	Initializes position, orientation, direction, and full health on `PlayerObj`.

	@param PlayerObj Player -- Target `Player` OOP instance.
	@param InitialPosition Vector3? -- Optional spawn position.
	@param InitialOrientation Vector3? -- Optional initial orientation.
	@param InitialDirection Vector3? -- Optional initial facing direction.
]=]
function Player.Initialize(
	PlayerObj: Player,
	InitialPosition: Vector3?,
	InitialOrientation: Vector3?,
	InitialDirection: Vector3?
)
	PlayerObj:Initialize(InitialPosition, InitialOrientation, InitialDirection)
end

--[=[
	Advances player movement, jumping, and BVH/HashGrid collision by `Dt`.

	@param PlayerObj Player -- Target `Player` OOP instance.
	@param Dt number -- Frame delta time in seconds.
	@param BvhRoot BvhSystem.Node? -- Optional world triangle BVH root.
	@param Grid HashGridSystem.HashGrid? -- Optional broadphase HashGrid.
	@param MoveDirection Vector3? -- Optional horizontal movement direction.
	@param JumpRequested boolean? -- Optional jump request flag.
]=]
function Player.Step(
	PlayerObj: Player,
	Dt: number,
	BvhRoot: BvhSystem.Node?,
	Grid: HashGridSystem.HashGrid?,
	MoveDirection: Vector3?,
	JumpRequested: boolean?
)
	PlayerObj:Step(Dt, BvhRoot, Grid, MoveDirection, JumpRequested)
end

--[=[
	Shuts down player simulation and resets `PlayerObj` state to defaults.

	@param PlayerObj Player -- Target `Player` OOP instance.
]=]
function Player.Shutdown(PlayerObj: Player)
	PlayerObj:Shutdown()
end

--[=[
	Returns the `HealthChanged` signal for `PlayerObj`, or the shared singleton signal.

	@param PlayerObj Player? -- Optional `Player` OOP instance.
	@return any -- GoodSignal emitting `(NewHealth, MaxHealth)`.
]=]
function Player.GetHealthChangedSignal(PlayerObj: Player?): any
	if PlayerObj ~= nil then
		return PlayerObj.HealthChanged
	end
	return PlayerSystem.HealthChanged
end

-- ============================================================================
-- 2. COMBAT MATH & MULTIPLAYER ECS REGISTRY
-- ============================================================================

--[=[
	Computes clamped damage dealt against `CurrentHealth`, rejecting NaN or non-positive amounts.

	@param CurrentHealth number -- Current health value.
	@param Amount number -- Requested damage amount.
	@return (number, number) -- `(ActualDamageDealt, NewHealth)`.
]=]
function Player.ComputeDamage(CurrentHealth: number, Amount: number): (number, number)
	return PlayerCombatHelper.ComputeDamage(CurrentHealth, Amount)
end

--[=[
	Computes clamped health restored toward `MaxHealth`, rejecting NaN or non-positive amounts.

	@param CurrentHealth number -- Current health value.
	@param MaxHealth number -- Maximum health value.
	@param Amount number -- Requested heal amount.
	@return (number, number) -- `(ActualHealed, NewHealth)`.
]=]
function Player.ComputeHeal(CurrentHealth: number, MaxHealth: number, Amount: number): (number, number)
	return PlayerCombatHelper.ComputeHeal(CurrentHealth, MaxHealth, Amount)
end

--[=[
	Registers a Roblox `Player` (or mock player table) into ECS storage and `OopLinker`.

	@param PlayerInstance any -- Roblox `Player` or mock descriptor table.
	@param Storage EcsTypes.EcsStorageTable -- Target ECS storage.
	@param Linker any? -- Optional `OopLinker` override.
	@return PlayerRecord? -- Bound player record, or `nil` if allocation failed.
]=]
function Player.RegisterPlayer(PlayerInstance: any, Storage: EcsTypes.EcsStorageTable, Linker: any?): PlayerRecord?
	return PlayerService.RegisterPlayer(PlayerInstance, Storage, Linker)
end

--[=[
	Unregisters `PlayerInstance` from `PlayerService`, freeing its ECS slot and OOP link.

	@param PlayerInstance any -- Roblox `Player` or mock descriptor table.
	@param Storage EcsTypes.EcsStorageTable -- Target ECS storage.
	@param Linker any? -- Optional `OopLinker` override.
]=]
function Player.RemovePlayer(PlayerInstance: any, Storage: EcsTypes.EcsStorageTable, Linker: any?)
	PlayerService.RemovePlayer(PlayerInstance, Storage, Linker)
end

--[=[
	Returns the active `PlayerRecord` for `PlayerInstance`, or `nil` when absent.

	@param PlayerInstance any -- Roblox `Player` or mock descriptor table.
	@return PlayerRecord? -- Registered player record.
]=]
function Player.GetPlayerRecord(PlayerInstance: any): PlayerRecord?
	return PlayerService.GetPlayerRecord(PlayerInstance)
end

--[=[
	Exports active replicated player registry entries for client sync.

	@return { RegistryEntry } -- Active player registry list.
]=]
function Player.ExportRegistryEntries(): { RegistryEntry }
	return PlayerService.ExportRegistryEntries()
end

--[=[
	Re-applies `PlayerCollisionRadius` and `SlideSkinWidth` to the running collision code.
]=]
function Player.Apply()
	Collision.Reconfigure()
end

return Player
