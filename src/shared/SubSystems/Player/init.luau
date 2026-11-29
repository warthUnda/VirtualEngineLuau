--!strict
--!native
--!optimize 2

--[=[
	@class Player
	OOP local player controller managing movement, gravity, collision resolution,
	and player health/damage state for VirtualEngine gameplay.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const ConfigsFolder = SharedFolder:WaitForChild("Configs")
const SystemsFolder = SharedFolder:WaitForChild("Systems")
const SharedGameplayFolder = ReplicatedStorage:WaitForChild("SharedGameplay")

-- Libraries --
const Bvh = require(SystemsFolder:WaitForChild("Bvh"))
const HashGrid = require(SystemsFolder:WaitForChild("HashGrid"))
const GoodSignal = require(ReplicatedStorage:WaitForChild("Packages"):WaitForChild("GoodSignal"))
const CameraConfig = require(game:GetService("ReplicatedStorage"):WaitForChild("SharedGameplay"):WaitForChild("Configs"):WaitForChild("CameraConfig"))
const PlayerPhysicsConfig = require(game:GetService("ReplicatedStorage"):WaitForChild("SharedGameplay"):WaitForChild("Configs"):WaitForChild("PlayerPhysics"))
const DamageConfigs = require(SharedGameplayFolder:WaitForChild("Configs"):WaitForChild("DamageConfigs"))
const MovementApplier = require(script:WaitForChild("Physics"):WaitForChild("Controller"):WaitForChild("MovementApplier"))
const Collision = require(script:WaitForChild("Collision"))
const PlayerCombatHelper = require(script:WaitForChild("PlayerCombatHelper"))

-- Configs --
const JUMP_SPEED = 60 :: number
const MAX_STEP_TIME = 1 / 20 :: number
const DEFAULT_MAX_HEALTH = DamageConfigs.MaxHealth :: number

export type PlayerData = {
	Position: Vector3,
	Orientation: Vector3,
	Direction: Vector3,
	VelocityY: number,
	Grounded: boolean,
	Health: number,
	MaxHealth: number,
	Alive: boolean,
}

-- Tables --
const SharedHealthChangedSignal = GoodSignal.new()

const SingletonData: PlayerData = {
	Position = Vector3.zero,
	Orientation = Vector3.zero,
	Direction = Vector3.new(0, 0, -1),
	VelocityY = 0,
	Grounded = false,
	Health = DEFAULT_MAX_HEALTH,
	MaxHealth = DEFAULT_MAX_HEALTH,
	Alive = true,
}

local Player = {}
Player.__index = Player
Player.Data = SingletonData
Player.HealthChanged = SharedHealthChangedSignal

export type Player = typeof(setmetatable(
	{} :: {
		Enabled: boolean,
		Data: PlayerData,
		HealthChanged: typeof(SharedHealthChangedSignal),
	},
	Player
))

-- Functions --

-- ============================================================================
-- 1. CONSTRUCTOR & LIFECYCLE
-- ============================================================================

--[=[
	Constructs a new OOP `Player` instance. Pass `Isolated = true` in tests to
	allocate private `PlayerData` and signal state instead of the shared singleton.

	@param Isolated boolean? -- When true, creates private state isolated from live gameplay.
	@return Player -- Player OOP instance.
]=]
function Player.new(Isolated: boolean?): Player
	const DataTable: PlayerData = if Isolated == true
		then {
			Position = Vector3.zero,
			Orientation = Vector3.zero,
			Direction = Vector3.new(0, 0, -1),
			VelocityY = 0,
			Grounded = false,
			Health = DEFAULT_MAX_HEALTH,
			MaxHealth = DEFAULT_MAX_HEALTH,
			Alive = true,
		}
		else SingletonData
	const Signal = if Isolated == true then GoodSignal.new() else SharedHealthChangedSignal

	return setmetatable({
		Enabled = false,
		Data = DataTable,
		HealthChanged = Signal,
	}, Player)
end

--[=[
	Returns the shared `PlayerData` state table.

	@return PlayerData -- Live player simulation state.
]=]
function Player.GetData(): PlayerData
	return SingletonData
end

--[=[
	Initializes position, orientation, direction, and full health for this `Player`.

	@param InitialPosition Vector3? -- Optional spawn position.
	@param InitialOrientation Vector3? -- Optional initial orientation.
	@param InitialDirection Vector3? -- Optional initial facing direction.
]=]
function Player:Initialize(InitialPosition: Vector3?, InitialOrientation: Vector3?, InitialDirection: Vector3?)
	if self.Enabled then
		return
	end

	const Data = self.Data :: PlayerData
	Data.Position = InitialPosition or Vector3.zero
	Data.Orientation = InitialOrientation or Vector3.zero
	Data.Direction = InitialDirection or Vector3.new(0, 0, -1)
	Data.VelocityY = 0
	Data.Grounded = false
	Data.MaxHealth = DEFAULT_MAX_HEALTH
	Data.Health = DEFAULT_MAX_HEALTH
	Data.Alive = true
	self.Enabled = true
	self.HealthChanged:Fire(Data.Health, Data.MaxHealth)
end

--[=[
	Advances player movement, jumping, and BVH/HashGrid collision by `Dt`.

	@param Dt number -- Frame delta time in seconds.
	@param BvhRoot Bvh.Node? -- World triangle BVH root.
	@param Grid HashGrid.HashGrid? -- Broadphase HashGrid.
]=]
function Player:Step(Dt: number, BvhRoot: Bvh.Node?, Grid: HashGrid.HashGrid?)
	const Data = self.Data :: PlayerData
	if not self.Enabled or not Data.Alive then
		return
	end

	const ClampedDt = math.min(Dt, MAX_STEP_TIME) :: number
	const MoveDirection = MovementApplier.step()
	if MoveDirection.Magnitude > 0 then
		Data.Direction = MoveDirection
	end

	if MovementApplier.consumejumprequest() and Data.Grounded then
		Data.VelocityY = JUMP_SPEED
		Data.Grounded = false
	end

	const Wanted = Data.Position + MoveDirection * PlayerPhysicsConfig.MoveSpeed * ClampedDt
	Data.Position, Data.VelocityY, Data.Grounded =
		Collision.Resolve(Wanted, Data.VelocityY, MoveDirection, ClampedDt, BvhRoot, Grid)
end

--[=[
	Shuts down player simulation and resets state to defaults.
]=]
function Player:Shutdown()
	const Data = self.Data :: PlayerData
	self.Enabled = false
	Data.Position = Vector3.zero
	Data.Orientation = Vector3.zero
	Data.Direction = Vector3.zero
	Data.VelocityY = 0
	Data.Grounded = false
	Data.Health = DEFAULT_MAX_HEALTH
	Data.MaxHealth = DEFAULT_MAX_HEALTH
	Data.Alive = true
end

-- ============================================================================
-- 2. SPATIAL & COMBAT ACCESSORS
-- ============================================================================

--[=[
	Returns the player's current world-space body center position.

	@return Vector3 -- Body center position.
]=]
function Player:GetPosition(): Vector3
	return self.Data.Position
end

--[=[
	Returns the player's current world-space eye position.

	@return Vector3 -- Eye position (`Position + CameraPlayerEyeOffset * Y`).
]=]
function Player:GetEyePosition(): Vector3
	const Pos = self.Data.Position
	return Vector3.new(Pos.X, Pos.Y + CameraConfig.CameraPlayerEyeOffset, Pos.Z)
end

--[=[
	Returns the player's current health.

	@return number -- Current health `[0, MaxHealth]`.
]=]
function Player:GetHealth(): number
	return self.Data.Health
end

--[=[
	Returns the player's maximum health.

	@return number -- Maximum health.
]=]
function Player:GetMaxHealth(): number
	return self.Data.MaxHealth
end

--[=[
	Returns true when the player has health remaining.

	@return boolean -- Alive status.
]=]
function Player:IsAlive(): boolean
	return self.Data.Alive and self.Data.Health > 0
end

--[=[
	Applies `Amount` damage to the player OOP object and fires `HealthChanged`.

	@param Amount number -- Positive damage amount.
	@return number -- Actual damage dealt.
]=]
function Player:TakeDamage(Amount: number): number
	const Data = self.Data :: PlayerData
	const Dealt: number, NewHealth: number = PlayerCombatHelper.ComputeDamage(Data.Health, Amount)
	if Dealt <= 0 then
		return 0
	end
	Data.Health = NewHealth
	Data.Alive = NewHealth > 0
	self.HealthChanged:Fire(NewHealth, Data.MaxHealth)
	return Dealt
end

--[=[
	Restores up to `Amount` health on the player OOP object and fires `HealthChanged`.

	@param Amount number -- Positive heal amount.
	@return number -- Actual health restored.
]=]
function Player:Heal(Amount: number): number
	const Data = self.Data :: PlayerData
	const Healed: number, NewHealth: number = PlayerCombatHelper.ComputeHeal(Data.Health, Data.MaxHealth, Amount)
	if Healed <= 0 then
		return 0
	end
	Data.Health = NewHealth
	self.HealthChanged:Fire(NewHealth, Data.MaxHealth)
	return Healed
end

--[=[
	Restores full health and optionally moves the player to `SpawnPosition`.

	@param SpawnPosition Vector3? -- Optional respawn position.
]=]
function Player:Respawn(SpawnPosition: Vector3?)
	const Data = self.Data :: PlayerData
	if SpawnPosition then
		Data.Position = SpawnPosition
	end
	Data.VelocityY = 0
	Data.Grounded = false
	Data.Health = Data.MaxHealth
	Data.Alive = true
	self.HealthChanged:Fire(Data.Health, Data.MaxHealth)
end

return Player
