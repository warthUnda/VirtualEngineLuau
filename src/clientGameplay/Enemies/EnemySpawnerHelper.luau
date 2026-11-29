--!strict
--!native
--!optimize 2

--[=[
	@class EnemySpawnerHelper
	Stateless spawn-position calculation and closest-hit raycast selection
	helpers for `EnemyGameplay`.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedGameplayFolder = ReplicatedStorage:WaitForChild("SharedGameplay")
const GameplaySystemsFolder = SharedGameplayFolder:WaitForChild("Systems")
const GameplaySubSystemsFolder = SharedGameplayFolder:WaitForChild("SubSystems")

-- Libraries --
const Bvh = require(GameplaySystemsFolder:WaitForChild("Bvh"))
const GameObject = require(GameplaySubSystemsFolder:WaitForChild("GameObject"))
const EnemyConfigs = require(SharedGameplayFolder:WaitForChild("Configs"):WaitForChild("EnemyConfigs"))

-- Configs --
const SPAWN_RADIUS = EnemyConfigs.EnemySpawnRadius :: number
const HEIGHT_OFFSET = EnemyConfigs.EnemySpawnHeightOffset :: number

-- Tables --
local EnemySpawnerHelper = {}

-- Functions --

-- ============================================================================
-- 1. SPAWN & RAYCAST HELPERS
-- ============================================================================

--[=[
	Computes world spawn coordinates for enemy `Index` of `TotalCount` around `CenterPosition`,
	snapping vertically onto the ground via `BvhRoot` when available.

	@param Index number -- 1-based enemy index.
	@param TotalCount number -- Total number of enemies in the ring.
	@param CenterPosition Vector3 -- Player spawn reference position.
	@param BvhRoot Bvh.Node? -- World triangle BVH root for ground snapping.
	@return Vector3 -- World spawn position.
]=]
function EnemySpawnerHelper.ComputeRingSpawnPosition(
	Index: number,
	TotalCount: number,
	CenterPosition: Vector3,
	BvhRoot: Bvh.Node?
): Vector3
	const Angle = -math.pi * 0.5 + ((Index - 1) / math.max(1, TotalCount)) * (math.pi * 2) :: number
	const SpawnX = CenterPosition.X + math.cos(Angle) * SPAWN_RADIUS :: number
	const SpawnZ = CenterPosition.Z + math.sin(Angle) * SPAWN_RADIUS :: number
	local SpawnY = CenterPosition.Y :: number

	if BvhRoot then
		const GroundY = Bvh.GetGroundHeight(BvhRoot, SpawnX, CenterPosition.Y + 8, SpawnZ, 32)
		if GroundY ~= nil then
			SpawnY = GroundY + HEIGHT_OFFSET
		end
	end

	return Vector3.new(SpawnX, SpawnY, SpawnZ)
end

--[=[
	Finds the closest live `EnemyGameObject` intersected by `(Origin, Direction)` before any BVH wall.

	@param Enemies { GameObject.EnemyGameObject } -- Active enemy list.
	@param Origin Vector3 -- Ray origin.
	@param Direction Vector3 -- Ray aim direction.
	@param MaxRange number -- Maximum attack distance.
	@param BvhRoot Bvh.Node? -- World triangle BVH root for wall occlusion.
	@return (GameObject.EnemyGameObject?, number?) -- `(ClosestEnemy, HitDistance)` or `(nil, nil)`.
]=]
function EnemySpawnerHelper.FindClosestEnemyHit(
	Enemies: { GameObject.EnemyGameObject },
	Origin: Vector3,
	Direction: Vector3,
	MaxRange: number,
	BvhRoot: Bvh.Node?
): (GameObject.EnemyGameObject?, number?)
	return GameObject.FindClosestEnemyHit(Enemies, Origin, Direction, MaxRange, BvhRoot)
end

return EnemySpawnerHelper
