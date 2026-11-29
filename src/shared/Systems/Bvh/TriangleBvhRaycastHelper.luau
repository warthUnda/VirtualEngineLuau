--!strict
--!native
--!optimize 2

--[=[
	@class TriangleBvhRaycastHelper
	Iterative near-child-first BVH slab raycaster with inline Möller-Trumbore
	triangle intersection over flat `Nodes` and `Triangles` buffers.
]=]

const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

const BvhConfigs = require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Configs"):WaitForChild("BvhConfigs"))

const EPSILON = BvhConfigs.Epsilon :: number
const STACK_CAPACITY = 256 :: number
const TRI_STRIDE = 48 :: number
const NODE_STRIDE = 32 :: number

const TraversalStackBuf = buffer.create(STACK_CAPACITY * 4)
const TraversalDistBuf = buffer.create(STACK_CAPACITY * 8)

local TriangleBvhRaycastHelper = {}

function TriangleBvhRaycastHelper.RaycastBuffers(
	Nodes: buffer,
	Triangles: buffer,
	Ox: number, Oy: number, Oz: number,
	Dx: number, Dy: number, Dz: number,
	MaxDist: number
): (number, number)
	const InvX = if math.abs(Dx) < 1e-12 then (if Dx < 0 then -1e12 else 1e12) else 1 / Dx
	const InvY = if math.abs(Dy) < 1e-12 then (if Dy < 0 then -1e12 else 1e12) else 1 / Dy
	const InvZ = if math.abs(Dz) < 1e-12 then (if Dz < 0 then -1e12 else 1e12) else 1 / Dz

	const R1x, R2x = (buffer.readf32(Nodes, 0) - Ox) * InvX, (buffer.readf32(Nodes, 16) - Ox) * InvX
	const R1y, R2y = (buffer.readf32(Nodes, 4) - Oy) * InvY, (buffer.readf32(Nodes, 20) - Oy) * InvY
	const R1z, R2z = (buffer.readf32(Nodes, 8) - Oz) * InvZ, (buffer.readf32(Nodes, 24) - Oz) * InvZ
	const RootEnter = math.max(0, math.min(R1x, R2x), math.min(R1y, R2y), math.min(R1z, R2z))
	const RootExit = math.min(MaxDist, math.max(R1x, R2x), math.max(R1y, R2y), math.max(R1z, R2z))
	if RootEnter > RootExit then
		return MaxDist, -1
	end

	local BestT, BestTriIdx = MaxDist, -1
	buffer.writeu32(TraversalStackBuf, 0, 0)
	buffer.writef64(TraversalDistBuf, 0, RootEnter)
	local StackTop = 1 :: number

	while StackTop > 0 do
		StackTop -= 1
		if buffer.readf64(TraversalDistBuf, StackTop * 8) >= BestT then
			continue
		end

		const NodeOff = buffer.readu32(TraversalStackBuf, StackTop * 4) * NODE_STRIDE
		const FirstOrLeft = buffer.readu32(Nodes, NodeOff + 12)
		const LeafCount = buffer.readu32(Nodes, NodeOff + 28)

		if LeafCount > 0 then
			for TriIdx = FirstOrLeft, FirstOrLeft + LeafCount - 1 do
				const TOff = TriIdx * TRI_STRIDE
				const E1x, E1y, E1z = buffer.readf32(Triangles, TOff + 12), buffer.readf32(Triangles, TOff + 16), buffer.readf32(Triangles, TOff + 20)
				const E2x, E2y, E2z = buffer.readf32(Triangles, TOff + 24), buffer.readf32(Triangles, TOff + 28), buffer.readf32(Triangles, TOff + 32)
				const Px, Py, Pz = Dy * E2z - Dz * E2y, Dz * E2x - Dx * E2z, Dx * E2y - Dy * E2x
				const Det = E1x * Px + E1y * Py + E1z * Pz
				if math.abs(Det) < EPSILON then continue end

				const InvDet = 1 / Det
				const Sx, Sy, Sz = Ox - buffer.readf32(Triangles, TOff), Oy - buffer.readf32(Triangles, TOff + 4), Oz - buffer.readf32(Triangles, TOff + 8)
				const U = (Sx * Px + Sy * Py + Sz * Pz) * InvDet
				if U < 0 or U > 1 then continue end

				const Qx, Qy, Qz = Sy * E1z - Sz * E1y, Sz * E1x - Sx * E1z, Sx * E1y - Sy * E1x
				const V = (Dx * Qx + Dy * Qy + Dz * Qz) * InvDet
				if V < 0 or U + V > 1 then continue end

				const T = (E2x * Qx + E2y * Qy + E2z * Qz) * InvDet
				if T > EPSILON and T < BestT then
					BestT, BestTriIdx = T, TriIdx
				end
			end
			continue
		end

		const RightIdx = FirstOrLeft + 1
		const LeftOff, RightOff = FirstOrLeft * NODE_STRIDE, RightIdx * NODE_STRIDE
		const L1x, L2x = (buffer.readf32(Nodes, LeftOff) - Ox) * InvX, (buffer.readf32(Nodes, LeftOff + 16) - Ox) * InvX
		const L1y, L2y = (buffer.readf32(Nodes, LeftOff + 4) - Oy) * InvY, (buffer.readf32(Nodes, LeftOff + 20) - Oy) * InvY
		const L1z, L2z = (buffer.readf32(Nodes, LeftOff + 8) - Oz) * InvZ, (buffer.readf32(Nodes, LeftOff + 24) - Oz) * InvZ
		const LEnter = math.max(0, math.min(L1x, L2x), math.min(L1y, L2y), math.min(L1z, L2z))
		const LHit = LEnter <= math.min(BestT, math.max(L1x, L2x), math.max(L1y, L2y), math.max(L1z, L2z))

		const K1x, K2x = (buffer.readf32(Nodes, RightOff) - Ox) * InvX, (buffer.readf32(Nodes, RightOff + 16) - Ox) * InvX
		const K1y, K2y = (buffer.readf32(Nodes, RightOff + 4) - Oy) * InvY, (buffer.readf32(Nodes, RightOff + 20) - Oy) * InvY
		const K1z, K2z = (buffer.readf32(Nodes, RightOff + 8) - Oz) * InvZ, (buffer.readf32(Nodes, RightOff + 24) - Oz) * InvZ
		const REnter = math.max(0, math.min(K1x, K2x), math.min(K1y, K2y), math.min(K1z, K2z))
		const RHit = REnter <= math.min(BestT, math.max(K1x, K2x), math.max(K1y, K2y), math.max(K1z, K2z))

		if LHit and RHit and StackTop + 2 <= STACK_CAPACITY then
			const FarIdx, FarEnter = if LEnter <= REnter then RightIdx else FirstOrLeft, if LEnter <= REnter then REnter else LEnter
			const NearIdx, NearEnter = if LEnter <= REnter then FirstOrLeft else RightIdx, if LEnter <= REnter then LEnter else REnter
			buffer.writeu32(TraversalStackBuf, StackTop * 4, FarIdx); buffer.writef64(TraversalDistBuf, StackTop * 8, FarEnter); StackTop += 1
			buffer.writeu32(TraversalStackBuf, StackTop * 4, NearIdx); buffer.writef64(TraversalDistBuf, StackTop * 8, NearEnter); StackTop += 1
		elseif LHit and StackTop < STACK_CAPACITY then
			buffer.writeu32(TraversalStackBuf, StackTop * 4, FirstOrLeft); buffer.writef64(TraversalDistBuf, StackTop * 8, LEnter); StackTop += 1
		elseif RHit and StackTop < STACK_CAPACITY then
			buffer.writeu32(TraversalStackBuf, StackTop * 4, RightIdx); buffer.writef64(TraversalDistBuf, StackTop * 8, REnter); StackTop += 1
		end
	end

	return BestT, BestTriIdx
end

return TriangleBvhRaycastHelper
