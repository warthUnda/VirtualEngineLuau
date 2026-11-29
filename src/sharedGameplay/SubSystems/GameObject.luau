--!strict
--!native
--!optimize 2

--[=[
	@class GameObjectFacade
	Gameplay-facing facade over `Shared.SubSystems.GameObject` unifying `GameObject`,
	`SpriteGameObject`, `EnemyGameObject`, and raycast/line-of-sight utilities.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const SystemsFolder = SharedFolder:WaitForChild("Systems")
const GameObjectFolder = SharedFolder:WaitForChild("SubSystems"):WaitForChild("GameObject")

-- Libraries --
const BvhSystem = require(SystemsFolder:WaitForChild("Bvh"))
const GameObjectBase = require(GameObjectFolder)
const SpriteGameObject = require(GameObjectFolder:WaitForChild("SpriteGameObject"))
const EnemyGameObject = require(GameObjectFolder:WaitForChild("EnemyGameObject"))
const EnemyGameObjectHelper = require(GameObjectFolder:WaitForChild("EnemyGameObjectHelper"))

export type GameObject = GameObjectBase.GameObject
export type GameObjectProps = GameObjectBase.GameObjectProps
export type BillboardMode = SpriteGameObject.BillboardMode
export type SpriteGameObject = SpriteGameObject.SpriteGameObject
export type SpriteGameObjectProps = SpriteGameObject.SpriteGameObjectProps
export type EnemyGameObject = EnemyGameObject.EnemyGameObject
export type EnemyGameObjectProps = EnemyGameObject.EnemyGameObjectProps

-- Tables --
local GameObject = {
	Base = GameObjectBase,
	Sprite = SpriteGameObject,
	Enemy = EnemyGameObject,
}

-- Functions --

-- ============================================================================
-- 1. CONSTRUCTORS & POLYMORPHIC INHERITANCE
-- ============================================================================

--[=[
	Constructs a base `GameObject` instance.

	@param Props GameObjectProps? -- Optional initial transform and visibility properties.
	@return GameObject -- Newly constructed `GameObject`.
]=]
function GameObject.New(Props: GameObjectProps?): GameObject
	return GameObjectBase.new(Props)
end

--[=[
	Constructs a `SpriteGameObject` backed by `TextureTable`.

	@param Props SpriteGameObjectProps -- Transform and texture configuration.
	@return SpriteGameObject -- Newly constructed `SpriteGameObject`.
]=]
function GameObject.NewSprite(Props: SpriteGameObjectProps): SpriteGameObject
	return SpriteGameObject.new(Props)
end

--[=[
	Constructs an `EnemyGameObject` inheriting from `SpriteGameObject` and `GameObject`.

	@param Props EnemyGameObjectProps? -- Optional transform, texture, and combat configuration.
	@return EnemyGameObject -- Newly constructed `EnemyGameObject`.
]=]
function GameObject.NewEnemy(Props: EnemyGameObjectProps?): EnemyGameObject
	return EnemyGameObject.new(Props)
end

--[=[
	Creates a polymorphic subclass table inheriting from `BaseClass`.

	@param BaseClass any -- Parent class table (`GameObject.Base`, `GameObject.Sprite`, etc.).
	@param SubClassName string -- `ClassName` assigned to the derived class.
	@return any -- Derived class table with metatable inheritance wired up.
]=]
function GameObject.Extend(BaseClass: any, SubClassName: string): any
	return GameObjectBase.Extend(BaseClass, SubClassName)
end

--[=[
	Checks whether `Object` is an instance of `TargetClassName`.

	@param Object any -- Candidate object table.
	@param TargetClassName string -- Target class name.
	@return boolean -- True when `Object` matches or inherits from `TargetClassName`.
]=]
function GameObject.IsA(Object: any, TargetClassName: string): boolean
	if type(Object) ~= "table" or type(Object.IsA) ~= "function" then
		return false
	end
	return Object:IsA(TargetClassName) == true
end

-- ============================================================================
-- 2. SPATIAL & COMBAT RAYCAST HELPERS
-- ============================================================================

--[=[
	Checks whether `Origin` has an unobstructed BVH line of sight to `Target` within `MaxRange`.

	@param Origin Vector3 -- Viewer world position.
	@param Target Vector3 -- Target world position.
	@param MaxRange number -- Maximum sight distance.
	@param BvhRoot BvhSystem.Node? -- Optional world triangle BVH root.
	@return (boolean, number) -- `(HasSight, DistanceToTarget)`.
]=]
function GameObject.HasLineOfSight(
	Origin: Vector3,
	Target: Vector3,
	MaxRange: number,
	BvhRoot: BvhSystem.Node?
): (boolean, number)
	return EnemyGameObjectHelper.HasLineOfSight(Origin, Target, MaxRange, BvhRoot)
end

--[=[
	Tests a ray `(Origin, Direction)` against an axis-aligned bounding box `[MinBounds, MaxBounds]`.

	@param Origin Vector3 -- World ray origin.
	@param Direction Vector3 -- Ray direction vector (normalized internally).
	@param MinBounds Vector3 -- Minimum AABB corner.
	@param MaxBounds Vector3 -- Maximum AABB corner.
	@param MaxDistance number -- Maximum valid hit distance.
	@return number? -- Closest hit distance within `MaxDistance`, or `nil`.
]=]
function GameObject.IntersectRayAABB(
	Origin: Vector3,
	Direction: Vector3,
	MinBounds: Vector3,
	MaxBounds: Vector3,
	MaxDistance: number
): number?
	const Mag = Direction.Magnitude :: number
	if Mag <= 1e-6 or MaxDistance <= 0 then
		return nil
	end
	const InvMag = 1 / Mag :: number
	return EnemyGameObjectHelper.IntersectRayAABB(
		Origin.X,
		Origin.Y,
		Origin.Z,
		Direction.X * InvMag,
		Direction.Y * InvMag,
		Direction.Z * InvMag,
		MinBounds.X,
		MinBounds.Y,
		MinBounds.Z,
		MaxBounds.X,
		MaxBounds.Y,
		MaxBounds.Z,
		MaxDistance
	)
end

--[=[
	Finds the closest live `EnemyGameObject` intersected by `(Origin, Direction)` before any BVH wall.

	@param Enemies { EnemyGameObject } -- Active enemy list.
	@param Origin Vector3 -- Ray origin.
	@param Direction Vector3 -- Ray aim direction.
	@param MaxRange number -- Maximum attack distance.
	@param BvhRoot BvhSystem.Node? -- Optional world triangle BVH root for wall occlusion.
	@return (EnemyGameObject?, number?) -- `(ClosestEnemy, HitDistance)` or `(nil, nil)`.
]=]
function GameObject.FindClosestEnemyHit(
	Enemies: { EnemyGameObject },
	Origin: Vector3,
	Direction: Vector3,
	MaxRange: number,
	BvhRoot: BvhSystem.Node?
): (EnemyGameObject?, number?)
	const WallDist = EnemyGameObjectHelper.ComputeBvhWallDistance(Origin, Direction, MaxRange, BvhRoot)
	local BestEnemy: EnemyGameObject? = nil
	local BestDist = WallDist :: number

	for _, Enemy: EnemyGameObject in ipairs(Enemies) do
		const HitDist = Enemy:IntersectRay(Origin, Direction, BestDist)
		if HitDist and HitDist < BestDist then
			BestDist = HitDist
			BestEnemy = Enemy
		end
	end

	if BestEnemy then
		return BestEnemy, BestDist
	end
	return nil, nil
end

return GameObject
