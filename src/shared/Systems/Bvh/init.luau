--!strict
--!optimize 2

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Libraries --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const BvhConfigs = require(SharedFolder:WaitForChild("Configs"):WaitForChild("BvhConfigs"))
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const TriangleBvhHelper = require(script:WaitForChild("TriangleBvhHelper"))

-- Configs --
const DEFAULT_MAX_DISTANCE = BvhConfigs.DefaultMaxDistance :: number
const TRI_STRIDE = TriangleBvhHelper.TriStride :: number
const HIT_RING_SIZE = 4 :: number

export type Triangle = {
	a: Vector3,
	b: Vector3,
	c: Vector3,
	centroid: Vector3,
}

export type Node = {
	min: Vector3,
	max: Vector3,
	Nodes: buffer,
	Triangles: buffer,
	NodeCount: number,
	TriCount: number,
}

export type Hit = {
	t: number,
	position: Vector3,
	normal: Vector3,
	triangle: Triangle,
}

-- Variables --
local NextHitRingSlot = 0 :: number

-- Tables --
const HitRing = table.create(HIT_RING_SIZE) :: { Hit }
for RingIdx = 1, HIT_RING_SIZE do
	HitRing[RingIdx] = {
		t = 0,
		position = Vector3.zero,
		normal = Vector3.yAxis,
		triangle = {
			a = Vector3.zero,
			b = Vector3.zero,
			c = Vector3.zero,
			centroid = Vector3.zero,
		},
	}
end

local BVH = {}

-- Functions --

-- ============================================================================
-- 1. TRIANGLE CONSTRUCTION & FLAT-BUFFER TREE BUILDERS
-- ============================================================================

--[=[
	Creates a `Triangle` descriptor compatible with `BVH.Build`.

	@param A Vector3 -- First vertex.
	@param B Vector3 -- Second vertex.
	@param C Vector3 -- Third vertex.
	@return Triangle -- Triangle table descriptor.
]=]
function BVH.NewTriangle(A: Vector3, B: Vector3, C: Vector3): Triangle
	return {
		a = A,
		b = B,
		c = C,
		centroid = (A + B + C) * (1 / 3),
	}
end

--[=[
	Builds a flat-buffer `Node` tree (`Nodes: buffer`, `Triangles: buffer`) from a `{ Triangle }` array.

	@param Tris { Triangle } -- Non-empty list of world-space triangles.
	@return Node -- Flat-buffer BVH root descriptor.
]=]
function BVH.Build(Tris: { Triangle }): Node
	const TriCount = #Tris
	assert(TriCount > 0, "BVH.Build needs at least one triangle")

	TriangleBvhHelper.EnsureScratchCapacity(TriCount)
	for Index = 1, TriCount do
		const Tri = Tris[Index]
		const A, B, C = Tri.a, Tri.b, Tri.c
		TriangleBvhHelper.WriteScratchTriangle(
			Index - 1,
			A.X, A.Y, A.Z,
			B.X, B.Y, B.Z,
			C.X, C.Y, C.Z
		)
	end

	const NodesBuf: buffer, TrisBuf: buffer, NodeCount: number, RootMin: Vector3, RootMax: Vector3 =
		TriangleBvhHelper.BuildFlatBuffers(TriCount)

	return {
		min = RootMin,
		max = RootMax,
		Nodes = NodesBuf,
		Triangles = TrisBuf,
		NodeCount = NodeCount,
		TriCount = TriCount,
	}
end

--[=[
	Builds a flat-buffer `Node` tree directly from ECS component buffers with zero intermediate `Triangle` table allocations.

	@param Storage EcsTypes.EcsStorageTable -- Source ECS storage.
	@param EntityCount number? -- Optional high-water entity count override.
	@return Node? -- Flat-buffer BVH root, or `nil` when no renderable geometry exists.
]=]
function BVH.BuildFromStorage(Storage: EcsTypes.EcsStorageTable, EntityCount: number?): Node?
	const ResolvedCount = EntityCount or (Storage.EntityCount or (buffer.len(Storage.Settings) // 4))
	const TriCount = TriangleBvhHelper.StageFromEcsStorage(Storage, ResolvedCount)
	if TriCount <= 0 then
		return nil
	end

	const NodesBuf: buffer, TrisBuf: buffer, NodeCount: number, RootMin: Vector3, RootMax: Vector3 =
		TriangleBvhHelper.BuildFlatBuffers(TriCount)

	return {
		min = RootMin,
		max = RootMax,
		Nodes = NodesBuf,
		Triangles = TrisBuf,
		NodeCount = NodeCount,
		TriCount = TriCount,
	}
end

-- ============================================================================
-- 2. ZERO-ALLOCATION FLAT-BUFFER RAYCAST
-- ============================================================================

--[=[
	Intersects a ray against the flat-buffer triangle BVH using an iterative buffer stack and pre-allocated hit ring.

	@param Root Node -- Flat-buffer BVH root from `BVH.Build` or `BVH.BuildFromStorage`.
	@param Origin Vector3 -- World-space ray origin.
	@param Direction Vector3 -- Ray direction vector.
	@param MaxDistance number? -- Maximum hit distance (defaults to `BvhConfigs.DefaultMaxDistance`).
	@return (Hit?, number?) -- `(HitRecord, Distance)` or `(nil, nil)` on miss.
]=]
function BVH.raycast(Root: Node, Origin: Vector3, Direction: Vector3, MaxDistance: number?): (Hit?, number?)
	const Mag = Direction.Magnitude
	if Mag <= 1e-9 or Root.TriCount <= 0 then
		return nil, nil
	end

	const InvMag = 1 / Mag
	const Dx, Dy, Dz = Direction.X * InvMag, Direction.Y * InvMag, Direction.Z * InvMag
	const Limit = MaxDistance or DEFAULT_MAX_DISTANCE
	if Limit ~= Limit or Limit <= 0 then
		return nil, nil
	end

	const BestT: number, BestTriIdx: number = TriangleBvhHelper.RaycastBuffers(
		Root.Nodes,
		Root.Triangles,
		Origin.X, Origin.Y, Origin.Z,
		Dx, Dy, Dz,
		Limit
	)
	if BestTriIdx < 0 then
		return nil, nil
	end

	NextHitRingSlot = (NextHitRingSlot % HIT_RING_SIZE) + 1
	const OutHit = HitRing[NextHitRingSlot]
	const OutTri = OutHit.triangle
	const TrisBuf = Root.Triangles
	const TOff = BestTriIdx * TRI_STRIDE

	const Ax = buffer.readf32(TrisBuf, TOff)
	const Ay = buffer.readf32(TrisBuf, TOff + 4)
	const Az = buffer.readf32(TrisBuf, TOff + 8)
	const E1x = buffer.readf32(TrisBuf, TOff + 12)
	const E1y = buffer.readf32(TrisBuf, TOff + 16)
	const E1z = buffer.readf32(TrisBuf, TOff + 20)
	const E2x = buffer.readf32(TrisBuf, TOff + 24)
	const E2y = buffer.readf32(TrisBuf, TOff + 28)
	const E2z = buffer.readf32(TrisBuf, TOff + 32)
	const Bx, By, Bz = Ax + E1x, Ay + E1y, Az + E1z
	const Cx, Cy, Cz = Ax + E2x, Ay + E2y, Az + E2z
	local Nx = E1y * E2z - E1z * E2y :: number
	local Ny = E1z * E2x - E1x * E2z :: number
	local Nz = E1x * E2y - E1y * E2x :: number
	const NLen = math.sqrt(Nx * Nx + Ny * Ny + Nz * Nz) :: number
	if NLen > 1e-12 then
		const InvN = 1 / NLen :: number
		Nx, Ny, Nz = Nx * InvN, Ny * InvN, Nz * InvN
	else
		Nx, Ny, Nz = 0, 1, 0
	end
	if (Nx * Dx + Ny * Dy + Nz * Dz) > 0 then
		Nx, Ny, Nz = -Nx, -Ny, -Nz
	end

	const VertA = Vector3.new(Ax, Ay, Az)
	const VertB = Vector3.new(Bx, By, Bz)
	const VertC = Vector3.new(Cx, Cy, Cz)
	OutTri.a = VertA
	OutTri.b = VertB
	OutTri.c = VertC
	OutTri.centroid = (VertA + VertB + VertC) * (1 / 3)

	OutHit.t = BestT
	OutHit.position = Vector3.new(Origin.X + Dx * BestT, Origin.Y + Dy * BestT, Origin.Z + Dz * BestT)
	OutHit.normal = Vector3.new(Nx, Ny, Nz)
	return OutHit, BestT
end

BVH.Raycast = BVH.raycast

return BVH
