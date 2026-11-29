--!strict
--!native
--!optimize 2

--[=[
	@class EnemyGameplay
	Client gameplay orchestrator that spawns and steps 5 OOP `EnemyGameObject`
	instances using texture `rbxassetid://110227447457956` and resolves raycast
	attacks with the `Player` OOP object.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedGameplayFolder = ReplicatedStorage:WaitForChild("SharedGameplay")
const GameplaySystemsFolder = SharedGameplayFolder:WaitForChild("Systems")
const GameplaySubSystemsFolder = SharedGameplayFolder:WaitForChild("SubSystems")

-- Libraries --
const Bvh = require(GameplaySystemsFolder:WaitForChild("Bvh"))
const Player = require(GameplaySubSystemsFolder:WaitForChild("Player"))
const OopLinker = require(GameplaySubSystemsFolder:WaitForChild("OopLinker"))
const GameObject = require(GameplaySubSystemsFolder:WaitForChild("GameObject"))
const EnemyConfigs = require(SharedGameplayFolder:WaitForChild("Configs"):WaitForChild("EnemyConfigs"))
const DamageConfigs = require(SharedGameplayFolder:WaitForChild("Configs"):WaitForChild("DamageConfigs"))
const EnemySpawnerHelper = require(script:WaitForChild("EnemySpawnerHelper"))

-- Configs --
const ENEMY_COUNT = EnemyConfigs.EnemyCount :: number
const ENEMY_TEXTURE_URL = EnemyConfigs.EnemyTextureUrl :: string
const ENEMY_TEXTURE_NAME = EnemyConfigs.EnemyTextureName :: string
const ENEMY_SIZE = EnemyConfigs.EnemySize :: Vector3
const PLAYER_ATTACK_DAMAGE = DamageConfigs.AttackDamage :: number
const PLAYER_ATTACK_RANGE = DamageConfigs.AttackRange :: number
const PLAYER_RESPAWN_DELAY = EnemyConfigs.PlayerRespawnDelay :: number

export type EnemyGameplayController = {
	Enemies: { GameObject.EnemyGameObject },
	ActiveLinker: OopLinker.OopLinker?,
	RespawnTimer: number,
	ClearEnemies: (self: EnemyGameplayController) -> (),
	SpawnEnemies: (
		self: EnemyGameplayController,
		Linker: OopLinker.OopLinker,
		CenterPosition: Vector3,
		BvhRoot: Bvh.Node?
	) -> { GameObject.EnemyGameObject },
	GetEnemies: (self: EnemyGameplayController) -> { GameObject.EnemyGameObject },
	Step: (
		self: EnemyGameplayController,
		Dt: number,
		PlayerObj: Player.Player,
		BvhRoot: Bvh.Node?,
		RespawnPosition: Vector3?
	) -> (),
	HandlePlayerAttack: (
		self: EnemyGameplayController,
		PlayerObj: Player.Player,
		AimDirection: Vector3,
		BvhRoot: Bvh.Node?
	) -> GameObject.EnemyGameObject?,
}

-- Tables --
local EnemyGameplay = {}
EnemyGameplay.__index = EnemyGameplay

-- Functions --

-- ============================================================================
-- 1. CONSTRUCTOR & LIFECYCLE
-- ============================================================================

--[=[
	Constructs an `EnemyGameplayController` managing a wave of `EnemyGameObject`s.

	@return EnemyGameplayController -- Newly constructed controller.
]=]
function EnemyGameplay.New(): EnemyGameplayController
	const Raw = {
		Enemies = {} :: { GameObject.EnemyGameObject },
		ActiveLinker = nil :: OopLinker.OopLinker?,
		RespawnTimer = 0 :: number,
	}
	return (setmetatable(Raw, EnemyGameplay) :: any) :: EnemyGameplayController
end

--[=[
	Clears active `EnemyGameObject` instances owned by this controller and releases their `OopLinker` slots.
]=]
function EnemyGameplay:ClearEnemies()
	const Linker = self.ActiveLinker
	for _, Enemy: GameObject.EnemyGameObject in ipairs(self.Enemies) do
		if Linker then
			OopLinker.ReleaseStandalone(Linker, Enemy)
		end
		Enemy:Destroy()
	end
	table.clear(self.Enemies)
	self.ActiveLinker = nil
	self.RespawnTimer = 0
end

--[=[
	Spawns 5 OOP `EnemyGameObject` instances around `CenterPosition` using
	texture asset `rbxassetid://110227447457956` and registers them in `Linker`.

	@param Linker OopLinker.OopLinker -- OopLinker instance used by `QuadRenderer`.
	@param CenterPosition Vector3 -- Spawn center reference (typically player spawn).
	@param BvhRoot Bvh.Node? -- World triangle BVH root for floor placement.
	@return { GameObject.EnemyGameObject } -- Spawned list of 5 enemies.
]=]
function EnemyGameplay:SpawnEnemies(
	Linker: OopLinker.OopLinker,
	CenterPosition: Vector3,
	BvhRoot: Bvh.Node?
): { GameObject.EnemyGameObject }
	self:ClearEnemies()
	self.ActiveLinker = Linker

	for Index = 1, ENEMY_COUNT do
		const SpawnPos = EnemySpawnerHelper.ComputeRingSpawnPosition(Index, ENEMY_COUNT, CenterPosition, BvhRoot)
		const InitialDir = CenterPosition - SpawnPos
		const Enemy = GameObject.NewEnemy({
			Position = SpawnPos,
			Size = ENEMY_SIZE,
			Direction = InitialDir,
			TextureUrl = ENEMY_TEXTURE_URL,
			TextureName = ENEMY_TEXTURE_NAME,
			BillboardMode = "Cylindrical",
		})
		OopLinker.AddStandalone(Linker, Enemy)
		table.insert(self.Enemies, Enemy)
	end

	return self.Enemies
end

--[=[
	Returns the active list of spawned `EnemyGameObject` instances.

	@return { GameObject.EnemyGameObject } -- Active spawned enemy instances.
]=]
function EnemyGameplay:GetEnemies(): { GameObject.EnemyGameObject }
	return self.Enemies
end

-- ============================================================================
-- 2. FRAME STEP & PLAYER RAYCAST ATTACKS
-- ============================================================================

--[=[
	Updates all active enemies against the `Player` OOP object and handles player respawn on death.

	@param Dt number -- Frame delta time in seconds.
	@param PlayerObj Player.Player -- Local Player OOP object.
	@param BvhRoot Bvh.Node? -- World triangle BVH root.
	@param RespawnPosition Vector3? -- Optional respawn position when player health reaches 0.
]=]
function EnemyGameplay:Step(
	Dt: number,
	PlayerObj: Player.Player,
	BvhRoot: Bvh.Node?,
	RespawnPosition: Vector3?
)
	if not PlayerObj:IsAlive() then
		self.RespawnTimer += Dt
		if self.RespawnTimer >= PLAYER_RESPAWN_DELAY then
			self.RespawnTimer = 0
			PlayerObj:Respawn(RespawnPosition)
		end
	else
		self.RespawnTimer = 0
	end

	for _, Enemy: GameObject.EnemyGameObject in ipairs(self.Enemies) do
		Enemy:UpdateWithPlayer(Dt, PlayerObj, BvhRoot)
	end
end

--[=[
	Casts a ray from the `Player` OOP object's eye position along `AimDirection` and
	applies damage to the closest visible `EnemyGameObject` hit before any wall.

	@param PlayerObj Player.Player -- Attacking Player OOP object.
	@param AimDirection Vector3 -- Normalized camera look direction.
	@param BvhRoot Bvh.Node? -- World triangle BVH root.
	@return GameObject.EnemyGameObject? -- Hit enemy if any, or `nil`.
]=]
function EnemyGameplay:HandlePlayerAttack(
	PlayerObj: Player.Player,
	AimDirection: Vector3,
	BvhRoot: Bvh.Node?
): GameObject.EnemyGameObject?
	if not PlayerObj:IsAlive() then
		return nil
	end

	const Origin = PlayerObj:GetEyePosition()
	const ClosestEnemy: GameObject.EnemyGameObject? = EnemySpawnerHelper.FindClosestEnemyHit(
		self.Enemies,
		Origin,
		AimDirection,
		PLAYER_ATTACK_RANGE,
		BvhRoot
	)
	if not ClosestEnemy then
		return nil
	end
	ClosestEnemy:TakeDamage(PLAYER_ATTACK_DAMAGE)
	return ClosestEnemy
end

return EnemyGameplay
