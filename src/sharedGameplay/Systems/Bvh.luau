--!strict
--!native
--!optimize 2

--[=[
	@class BvhFacade
	Gameplay-facing facade over `Shared.Systems.Bvh` exposing flat-buffer triangle
	BVH construction, raycasting, line-of-sight tests, wall clipping, and ground height probes.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const ConfigsFolder = SharedFolder:WaitForChild("Configs")
const SystemsFolder = SharedFolder:WaitForChild("Systems")

-- Libraries --
const BvhConfigs = require(ConfigsFolder:WaitForChild("BvhConfigs"))
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const BvhSystem = require(SystemsFolder:WaitForChild("Bvh"))

-- Configs --
const DEFAULT_MAX_DISTANCE = BvhConfigs.DefaultMaxDistance :: number
const DEFAULT_GROUND_PROBE_DROP = 64 :: number
const DOWN_VECTOR = Vector3.new(0, -1, 0)

export type Triangle = BvhSystem.Triangle
export type Node = BvhSystem.Node
export type Hit = BvhSystem.Hit

-- Tables --
local Bvh = {}

-- Functions --

-- ============================================================================
-- 1. TREE CONSTRUCTION
-- ============================================================================

--[=[
	Creates a `Triangle` descriptor compatible with `Bvh.Build`.

	@param A Vector3 -- First triangle vertex.
	@param B Vector3 -- Second triangle vertex.
	@param C Vector3 -- Third triangle vertex.
	@return Triangle -- Triangle table descriptor.
]=]
function Bvh.NewTriangle(A: Vector3, B: Vector3, C: Vector3): Triangle
	return BvhSystem.NewTriangle(A, B, C)
end

--[=[
	Builds a flat-buffer BVH `Node` tree from a non-empty list of triangles.

	@param Tris { Triangle } -- World-space triangle list.
	@return Node -- Flat-buffer BVH root descriptor.
]=]
function Bvh.Build(Tris: { Triangle }): Node
	return BvhSystem.Build(Tris)
end

--[=[
	Builds a flat-buffer BVH `Node` tree directly from ECS component storage buffers.

	@param Storage EcsTypes.EcsStorageTable -- Source ECS storage.
	@param EntityCount number? -- Optional high-water entity count override.
	@return Node? -- Flat-buffer BVH root, or `nil` if no renderable geometry exists.
]=]
function Bvh.BuildFromStorage(Storage: EcsTypes.EcsStorageTable, EntityCount: number?): Node?
	return BvhSystem.BuildFromStorage(Storage, EntityCount)
end

--[=[
	Returns `true` when `Root` is `nil` or contains zero triangles.

	@param Root Node? -- Optional BVH root.
	@return boolean -- True when no geometry can be intersected.
]=]
function Bvh.IsEmpty(Root: Node?): boolean
	return Root == nil or Root.TriCount <= 0
end

-- ============================================================================
-- 2. RAYCASTING & GAMEPLAY SPATIAL QUERIES
-- ============================================================================

--[=[
	Casts a ray against the flat-buffer triangle BVH.

	@param Root Node? -- Flat-buffer BVH root (`nil` always misses).
	@param Origin Vector3 -- World-space ray origin.
	@param Direction Vector3 -- Ray direction vector.
	@param MaxDistance number? -- Optional maximum hit distance.
	@return (Hit?, number?) -- `(HitRecord, Distance)` or `(nil, nil)` on miss.
]=]
function Bvh.Raycast(Root: Node?, Origin: Vector3, Direction: Vector3, MaxDistance: number?): (Hit?, number?)
	if Root == nil then
		return nil, nil
	end
	return BvhSystem.raycast(Root, Origin, Direction, MaxDistance)
end

--[=[
	Checks whether `Origin` has an unobstructed line of sight to `Target` within `MaxRange`.

	@param Root Node? -- Optional world triangle BVH root.
	@param Origin Vector3 -- Viewer world position.
	@param Target Vector3 -- Target world position.
	@param MaxRange number? -- Optional maximum sight distance (defaults to `BvhConfigs.DefaultMaxDistance`).
	@return (boolean, number) -- `(HasSight, DistanceToTarget)`.
]=]
function Bvh.HasLineOfSight(Root: Node?, Origin: Vector3, Target: Vector3, MaxRange: number?): (boolean, number)
	const Limit = MaxRange or DEFAULT_MAX_DISTANCE :: number
	const Delta = Target - Origin
	const Dist = Delta.Magnitude :: number
	if Dist > Limit then
		return false, Dist
	end
	if Dist <= 1e-4 or Root == nil then
		return true, Dist
	end

	const CheckDist = math.max(0.01, Dist - 0.1) :: number
	const Hit = BvhSystem.raycast(Root, Origin, Delta, CheckDist)
	return Hit == nil, Dist
end

--[=[
	Returns the closest wall distance along `(Origin, Direction)`, capped at `MaxDistance`.

	@param Root Node? -- Optional world triangle BVH root.
	@param Origin Vector3 -- Ray origin.
	@param Direction Vector3 -- Ray direction.
	@param MaxDistance number -- Maximum ray distance.
	@return number -- Closest hit distance, or `MaxDistance` when unobstructed.
]=]
function Bvh.GetWallDistance(Root: Node?, Origin: Vector3, Direction: Vector3, MaxDistance: number): number
	if Root == nil then
		return MaxDistance
	end
	const _Hit, HitDist = BvhSystem.raycast(Root, Origin, Direction, MaxDistance)
	if HitDist and HitDist < MaxDistance then
		return HitDist
	end
	return MaxDistance
end

--[=[
	Probes straight downward from `(X, StartY, Z)` and returns the hit surface `Y` coordinate.

	@param Root Node? -- Optional world triangle BVH root.
	@param X number -- World X coordinate.
	@param StartY number -- Probe start height.
	@param Z number -- World Z coordinate.
	@param MaxDrop number? -- Optional downward search distance (defaults to `64`).
	@return number? -- Ground surface Y coordinate, or `nil` when no floor is hit.
]=]
function Bvh.GetGroundHeight(Root: Node?, X: number, StartY: number, Z: number, MaxDrop: number?): number?
	if Root == nil then
		return nil
	end
	const DropLimit = MaxDrop or DEFAULT_GROUND_PROBE_DROP :: number
	const _Hit, HitDist = BvhSystem.raycast(Root, Vector3.new(X, StartY, Z), DOWN_VECTOR, DropLimit)
	if HitDist == nil then
		return nil
	end
	return StartY - HitDist
end

return Bvh
