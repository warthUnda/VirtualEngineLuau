--!strict
--!native
--!optimize 2

--[=[
	@class EnemyGameObjectHelper
	Stateless zero-allocation ray-AABB intersection and BVH line-of-sight
	utilities shared by `EnemyGameObject` and `EnemyGameplay`.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const SystemsFolder = SharedFolder:WaitForChild("Systems")

-- Libraries --
const Bvh = require(SystemsFolder:WaitForChild("Bvh"))

-- Tables --
local EnemyGameObjectHelper = {}

-- Functions --

-- ============================================================================
-- 1. SCALAR RAY-AABB & BVH LINE-OF-SIGHT QUERIES
-- ============================================================================

--[=[
	Tests a ray `(Origin, UnitDir)` up to `MaxDistance` against an axis-aligned box `[Min, Max]`.
	Zero heap allocations; safe for per-frame and combat queries.

	@param OriginX number -- Ray origin X.
	@param OriginY number -- Ray origin Y.
	@param OriginZ number -- Ray origin Z.
	@param DirX number -- Normalized ray direction X.
	@param DirY number -- Normalized ray direction Y.
	@param DirZ number -- Normalized ray direction Z.
	@param MinX number -- Box minimum X.
	@param MinY number -- Box minimum Y.
	@param MinZ number -- Box minimum Z.
	@param MaxX number -- Box maximum X.
	@param MaxY number -- Box maximum Y.
	@param MaxZ number -- Box maximum Z.
	@param MaxDistance number -- Maximum valid hit distance.
	@return number? -- Closest non-negative hit distance within `MaxDistance`, or `nil`.
]=]
function EnemyGameObjectHelper.IntersectRayAABB(
	OriginX: number,
	OriginY: number,
	OriginZ: number,
	DirX: number,
	DirY: number,
	DirZ: number,
	MinX: number,
	MinY: number,
	MinZ: number,
	MaxX: number,
	MaxY: number,
	MaxZ: number,
	MaxDistance: number
): number?
	local TMin = 0 :: number
	local TMax = MaxDistance :: number

	if math.abs(DirX) < 1e-8 then
		if OriginX < MinX or OriginX > MaxX then
			return nil
		end
	else
		const InvX = 1 / DirX :: number
		local T1 = (MinX - OriginX) * InvX :: number
		local T2 = (MaxX - OriginX) * InvX :: number
		if T1 > T2 then
			T1, T2 = T2, T1
		end
		if T1 > TMin then
			TMin = T1
		end
		if T2 < TMax then
			TMax = T2
		end
		if TMin > TMax then
			return nil
		end
	end

	if math.abs(DirY) < 1e-8 then
		if OriginY < MinY or OriginY > MaxY then
			return nil
		end
	else
		const InvY = 1 / DirY :: number
		local T1 = (MinY - OriginY) * InvY :: number
		local T2 = (MaxY - OriginY) * InvY :: number
		if T1 > T2 then
			T1, T2 = T2, T1
		end
		if T1 > TMin then
			TMin = T1
		end
		if T2 < TMax then
			TMax = T2
		end
		if TMin > TMax then
			return nil
		end
	end

	if math.abs(DirZ) < 1e-8 then
		if OriginZ < MinZ or OriginZ > MaxZ then
			return nil
		end
	else
		const InvZ = 1 / DirZ :: number
		local T1 = (MinZ - OriginZ) * InvZ :: number
		local T2 = (MaxZ - OriginZ) * InvZ :: number
		if T1 > T2 then
			T1, T2 = T2, T1
		end
		if T1 > TMin then
			TMin = T1
		end
		if T2 < TMax then
			TMax = T2
		end
		if TMin > TMax then
			return nil
		end
	end

	if TMin < 0 or TMin > MaxDistance then
		return nil
	end
	return TMin
end

--[=[
	Checks whether `Origin` has an unobstructed BVH line of sight to `Target` within `MaxRange`.

	@param Origin Vector3 -- Viewer position.
	@param Target Vector3 -- Target position.
	@param MaxRange number -- Maximum sight distance.
	@param BvhRoot Bvh.Node? -- World triangle BVH root.
	@return (boolean, number) -- `(HasSight, DistanceToTarget)`.
]=]
function EnemyGameObjectHelper.HasLineOfSight(
	Origin: Vector3,
	Target: Vector3,
	MaxRange: number,
	BvhRoot: Bvh.Node?
): (boolean, number)
	const Delta = Target - Origin
	const Dist = Delta.Magnitude :: number
	if Dist > MaxRange then
		return false, Dist
	end
	if Dist <= 1e-4 then
		return true, 0
	end
	if not BvhRoot then
		return true, Dist
	end

	const CheckDist = math.max(0.01, Dist - 0.1) :: number
	const Hit, _HitDist = Bvh.raycast(BvhRoot, Origin, Delta, CheckDist)
	return Hit == nil, Dist
end

--[=[
	Returns the closest BVH wall distance along `(Origin, Direction)` capped at `MaxDistance`.

	@param Origin Vector3 -- Ray origin.
	@param Direction Vector3 -- Ray direction.
	@param MaxDistance number -- Maximum distance.
	@param BvhRoot Bvh.Node? -- World triangle BVH root.
	@return number -- Distance to nearest geometry hit, or `MaxDistance`.
]=]
function EnemyGameObjectHelper.ComputeBvhWallDistance(
	Origin: Vector3,
	Direction: Vector3,
	MaxDistance: number,
	BvhRoot: Bvh.Node?
): number
	if not BvhRoot then
		return MaxDistance
	end
	const _Hit, HitDist = Bvh.raycast(BvhRoot, Origin, Direction, MaxDistance)
	if HitDist and HitDist < MaxDistance then
		return HitDist
	end
	return MaxDistance
end

--[=[
	Casts a ray against the `Player` OOP object's body volume after clipping against `BvhRoot`.

	@param Origin Vector3 -- Ray origin.
	@param Direction Vector3 -- Ray direction.
	@param MaxDistance number -- Maximum ray distance.
	@param PlayerPosition Vector3 -- Player OOP body center position.
	@param Radius number -- Player horizontal radius.
	@param FeetOffset number -- Distance below center to feet.
	@param HeadOffset number -- Distance above center to top of head.
	@param BvhRoot Bvh.Node? -- World triangle BVH root.
	@return number? -- Hit distance if the ray hits the player before any wall, or `nil`.
]=]
function EnemyGameObjectHelper.RaycastPlayerBox(
	Origin: Vector3,
	Direction: Vector3,
	MaxDistance: number,
	PlayerPosition: Vector3,
	Radius: number,
	FeetOffset: number,
	HeadOffset: number,
	BvhRoot: Bvh.Node?
): number?
	const Mag = Direction.Magnitude :: number
	if Mag <= 1e-6 or MaxDistance <= 0 then
		return nil
	end
	const InvMag = 1 / Mag :: number
	const DirX = Direction.X * InvMag :: number
	const DirY = Direction.Y * InvMag :: number
	const DirZ = Direction.Z * InvMag :: number

	const WallDist = EnemyGameObjectHelper.ComputeBvhWallDistance(Origin, Direction, MaxDistance, BvhRoot)
	return EnemyGameObjectHelper.IntersectRayAABB(
		Origin.X,
		Origin.Y,
		Origin.Z,
		DirX,
		DirY,
		DirZ,
		PlayerPosition.X - Radius,
		PlayerPosition.Y - FeetOffset,
		PlayerPosition.Z - Radius,
		PlayerPosition.X + Radius,
		PlayerPosition.Y + HeadOffset,
		PlayerPosition.Z + Radius,
		WallDist
	)
end

--[=[
	Tests a normalized or unnormalized ray against an `EnemyGameObject`'s billboard hitbox.

	@param Origin Vector3 -- Ray origin.
	@param Direction Vector3 -- Ray direction.
	@param MaxDistance number -- Maximum ray distance.
	@param EnemyPosition Vector3 -- Enemy world position.
	@param EnemySize Vector3 -- Enemy world size.
	@return number? -- Hit distance within `MaxDistance`, or `nil`.
]=]
function EnemyGameObjectHelper.IntersectEnemyBounds(
	Origin: Vector3,
	Direction: Vector3,
	MaxDistance: number,
	EnemyPosition: Vector3,
	EnemySize: Vector3
): number?
	const Mag = Direction.Magnitude :: number
	if Mag <= 1e-6 or MaxDistance <= 0 then
		return nil
	end
	const InvMag = 1 / Mag :: number
	const HalfW = EnemySize.X * 0.5 :: number
	const HalfH = EnemySize.Y * 0.5 :: number
	const HalfD = math.max(EnemySize.X, EnemySize.Z) * 0.5 :: number

	return EnemyGameObjectHelper.IntersectRayAABB(
		Origin.X,
		Origin.Y,
		Origin.Z,
		Direction.X * InvMag,
		Direction.Y * InvMag,
		Direction.Z * InvMag,
		EnemyPosition.X - HalfW,
		EnemyPosition.Y - HalfH,
		EnemyPosition.Z - HalfD,
		EnemyPosition.X + HalfW,
		EnemyPosition.Y + HalfH,
		EnemyPosition.Z + HalfD,
		MaxDistance
	)
end

return EnemyGameObjectHelper
