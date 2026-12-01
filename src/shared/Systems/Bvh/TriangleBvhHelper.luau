--!strict
--!native
--!optimize 2

--[=[
	@class TriangleBvhHelper
	Zero-table flat-buffer SAH binned triangle BVH builder (`32B` nodes, `48B`
	triangles) and direct ECS world-triangle staging.
]=]

const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const BvhConfigs = require(SharedFolder:WaitForChild("Configs"):WaitForChild("BvhConfigs"))
const EcsConfigs = require(SharedFolder:WaitForChild("Configs"):WaitForChild("EcsConfigs"))
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const SettingsComponent = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Ecs"))
const VerticeFile = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Render"):WaitForChild("Geometry"):WaitForChild("Vertice"):WaitForChild("VerticeFile"))
const TriangleBvhRaycastHelper = require(script.Parent:WaitForChild("TriangleBvhRaycastHelper"))

const MAX_TRIS_PER_LEAF = math.max(1, BvhConfigs.MaxTrisPerLeaf :: number) :: number
const BIN_COUNT = 16 :: number
const MAX_BUILD_DEPTH = 48 :: number
const STACK_CAPACITY = 256 :: number
const TRI_STRIDE, BOUNDS_STRIDE, CENTROID_STRIDE, NODE_STRIDE = 48, 24, 12, 32

const SETTINGS_STRIDE = EcsConfigs.SettingsStride :: number
const POSITION_STRIDE = EcsConfigs.PositionStride :: number
const DIRECTION_STRIDE = EcsConfigs.DirectionStride :: number
const SIZE_STRIDE = EcsConfigs.SizeStride :: number
const RENDER_MASK = SettingsComponent.RenderMask :: number
const SHAPE_ID_OFFSET = SettingsComponent.ShapeIdBitOffset :: number
const MAX_SHAPE_ID = SettingsComponent.MaxShapeId :: number

local ScratchTriCapacity = 0 :: number
local RawTrisBuf, BoundsBuf, CentroidsBuf, OrderBuf = buffer.create(0), buffer.create(0), buffer.create(0), buffer.create(0)
const WorldVertsScratch = buffer.create(VerticeFile.MaxShapeVertices * 12)
const BuildStackBuf = buffer.create(STACK_CAPACITY * 16)
const BinCountsBuf = buffer.create(BIN_COUNT * 4)
const BinBoundsBuf = buffer.create(BIN_COUNT * 24)
const LeftCountsBuf = buffer.create(BIN_COUNT * 4)
const LeftAreasBuf = buffer.create(BIN_COUNT * 8)

local TriangleBvhHelper = {
	TriStride = TRI_STRIDE,
	NodeStride = NODE_STRIDE,
	RaycastBuffers = TriangleBvhRaycastHelper.RaycastBuffers,
}

function TriangleBvhHelper.EnsureScratchCapacity(RequiredTris: number)
	if RequiredTris <= ScratchTriCapacity then return end
	const NewCap = math.max(64, math.ceil(RequiredTris * 1.25)) :: number
	ScratchTriCapacity = NewCap
	RawTrisBuf = buffer.create(NewCap * TRI_STRIDE)
	BoundsBuf = buffer.create(NewCap * BOUNDS_STRIDE)
	CentroidsBuf = buffer.create(NewCap * CENTROID_STRIDE)
	OrderBuf = buffer.create(NewCap * 4)
end

function TriangleBvhHelper.WriteScratchTriangle(
	Slot: number,
	Ax: number, Ay: number, Az: number,
	Bx: number, By: number, Bz: number,
	Cx: number, Cy: number, Cz: number
)
	const E1x, E1y, E1z = Bx - Ax, By - Ay, Bz - Az
	const E2x, E2y, E2z = Cx - Ax, Cy - Ay, Cz - Az
	const CrX, CrY, CrZ = E1y * E2z - E1z * E2y, E1z * E2x - E1x * E2z, E1x * E2y - E1y * E2x
	const CrLen = math.sqrt(CrX * CrX + CrY * CrY + CrZ * CrZ)
	const InvLen = if CrLen > 1e-9 then 1 / CrLen else 0

	const TOff = Slot * TRI_STRIDE
	buffer.writef32(RawTrisBuf, TOff, Ax); buffer.writef32(RawTrisBuf, TOff + 4, Ay); buffer.writef32(RawTrisBuf, TOff + 8, Az)
	buffer.writef32(RawTrisBuf, TOff + 12, E1x); buffer.writef32(RawTrisBuf, TOff + 16, E1y); buffer.writef32(RawTrisBuf, TOff + 20, E1z)
	buffer.writef32(RawTrisBuf, TOff + 24, E2x); buffer.writef32(RawTrisBuf, TOff + 28, E2y); buffer.writef32(RawTrisBuf, TOff + 32, E2z)
	buffer.writef32(RawTrisBuf, TOff + 36, CrX * InvLen); buffer.writef32(RawTrisBuf, TOff + 40, CrY * InvLen); buffer.writef32(RawTrisBuf, TOff + 44, CrZ * InvLen)

	const BOff = Slot * BOUNDS_STRIDE
	buffer.writef32(BoundsBuf, BOff, math.min(Ax, Bx, Cx)); buffer.writef32(BoundsBuf, BOff + 4, math.min(Ay, By, Cy)); buffer.writef32(BoundsBuf, BOff + 8, math.min(Az, Bz, Cz))
	buffer.writef32(BoundsBuf, BOff + 12, math.max(Ax, Bx, Cx)); buffer.writef32(BoundsBuf, BOff + 16, math.max(Ay, By, Cy)); buffer.writef32(BoundsBuf, BOff + 20, math.max(Az, Bz, Cz))

	const COff = Slot * CENTROID_STRIDE
	buffer.writef32(CentroidsBuf, COff, (Ax + Bx + Cx) * (1 / 3))
	buffer.writef32(CentroidsBuf, COff + 4, (Ay + By + Cy) * (1 / 3))
	buffer.writef32(CentroidsBuf, COff + 8, (Az + Bz + Cz) * (1 / 3))
	buffer.writeu32(OrderBuf, Slot * 4, Slot)
end

function TriangleBvhHelper.StageFromEcsStorage(Storage: EcsTypes.EcsStorageTable, EntityCount: number): number
	const SetBuf, PosBuf, DirBuf, SizeBuf = Storage.Settings, Storage.Position, Storage.Direction, Storage.Size
	const MaxSlots = math.min(EntityCount, buffer.len(SetBuf) // SETTINGS_STRIDE)
	if MaxSlots <= 0 then return 0 end

	local EstimatedTris = 0 :: number
	for Idx = 0, MaxSlots - 1 do
		const Settings = buffer.readu32(SetBuf, Idx * SETTINGS_STRIDE)
		if bit32.band(Settings, RENDER_MASK) ~= RENDER_MASK then continue end
		const ShapeId = bit32.band(bit32.rshift(Settings, SHAPE_ID_OFFSET), MAX_SHAPE_ID)
		EstimatedTris += #VerticeFile.GetShapeData(ShapeId).Faces * 2
	end
	if EstimatedTris == 0 then return 0 end

	TriangleBvhHelper.EnsureScratchCapacity(EstimatedTris)
	local TriSlot = 0 :: number

	for Idx = 0, MaxSlots - 1 do
		const Settings = buffer.readu32(SetBuf, Idx * SETTINGS_STRIDE)
		if bit32.band(Settings, RENDER_MASK) ~= RENDER_MASK then continue end
		const SizeOff = Idx * SIZE_STRIDE
		const SX, SY, SZ = buffer.readf32(SizeBuf, SizeOff), buffer.readf32(SizeBuf, SizeOff + 4), buffer.readf32(SizeBuf, SizeOff + 8)
		if SX <= 0 or SY <= 0 or SZ <= 0 then continue end

		const HX, HY, HZ = SX * 0.5, SY * 0.5, SZ * 0.5
		const PosOff, DirOff = Idx * POSITION_STRIDE, Idx * DIRECTION_STRIDE
		const PX, PY, PZ = buffer.readf32(PosBuf, PosOff), buffer.readf32(PosBuf, PosOff + 4), buffer.readf32(PosBuf, PosOff + 8)
		const RX, RY, RZ = buffer.readf32(DirBuf, DirOff) * HX, buffer.readf32(DirBuf, DirOff + 4) * HX, buffer.readf32(DirBuf, DirOff + 8) * HX
		const UX, UY, UZ = buffer.readf32(DirBuf, DirOff + 12) * HY, buffer.readf32(DirBuf, DirOff + 16) * HY, buffer.readf32(DirBuf, DirOff + 20) * HY
		const LX, LY, LZ = buffer.readf32(DirBuf, DirOff + 24) * HZ, buffer.readf32(DirBuf, DirOff + 28) * HZ, buffer.readf32(DirBuf, DirOff + 32) * HZ

		const ShapeMesh = VerticeFile.GetShapeData(bit32.band(bit32.rshift(Settings, SHAPE_ID_OFFSET), MAX_SHAPE_ID))
		const LocalVerts = ShapeMesh.LocalVertices
		for VIdx = 1, ShapeMesh.VertexCount do
			const LV, VOff = LocalVerts[VIdx], (VIdx - 1) * 12
			buffer.writef32(WorldVertsScratch, VOff, PX + RX * LV.x + UX * LV.y + LX * LV.z)
			buffer.writef32(WorldVertsScratch, VOff + 4, PY + RY * LV.x + UY * LV.y + LY * LV.z)
			buffer.writef32(WorldVertsScratch, VOff + 8, PZ + RZ * LV.x + UZ * LV.y + LZ * LV.z)
		end

		for _, Face in ipairs(ShapeMesh.Faces) do
			const O0, O1, O2, O3 = Face.V0ByteOffset, Face.V1ByteOffset, Face.V2ByteOffset, Face.V3ByteOffset
			const V0x, V0y, V0z = buffer.readf32(WorldVertsScratch, O0), buffer.readf32(WorldVertsScratch, O0 + 4), buffer.readf32(WorldVertsScratch, O0 + 8)
			const V1x, V1y, V1z = buffer.readf32(WorldVertsScratch, O1), buffer.readf32(WorldVertsScratch, O1 + 4), buffer.readf32(WorldVertsScratch, O1 + 8)
			const V2x, V2y, V2z = buffer.readf32(WorldVertsScratch, O2), buffer.readf32(WorldVertsScratch, O2 + 4), buffer.readf32(WorldVertsScratch, O2 + 8)
			TriangleBvhHelper.WriteScratchTriangle(TriSlot, V0x, V0y, V0z, V1x, V1y, V1z, V2x, V2y, V2z)
			TriSlot += 1
			if O3 >= 0 then
				TriangleBvhHelper.WriteScratchTriangle(TriSlot, V0x, V0y, V0z, V2x, V2y, V2z, buffer.readf32(WorldVertsScratch, O3), buffer.readf32(WorldVertsScratch, O3 + 4), buffer.readf32(WorldVertsScratch, O3 + 8))
				TriSlot += 1
			end
		end
	end
	return TriSlot
end

local function partitionSahBins(Start: number, End: number, Count: number, Axis: number, AxisMin: number, Extent: number): number
	buffer.fill(BinCountsBuf, 0, 0, BIN_COUNT * 4)
	for B = 0, BIN_COUNT - 1 do
		const BB = B * 24
		buffer.writef32(BinBoundsBuf, BB, math.huge); buffer.writef32(BinBoundsBuf, BB + 4, math.huge); buffer.writef32(BinBoundsBuf, BB + 8, math.huge)
		buffer.writef32(BinBoundsBuf, BB + 12, -math.huge); buffer.writef32(BinBoundsBuf, BB + 16, -math.huge); buffer.writef32(BinBoundsBuf, BB + 20, -math.huge)
	end

	const BinScale, AxisOff = BIN_COUNT / Extent, Axis * 4
	for K = Start, End - 1 do
		const Slot = buffer.readu32(OrderBuf, K * 4)
		const Bin = math.clamp(math.floor((buffer.readf32(CentroidsBuf, Slot * CENTROID_STRIDE + AxisOff) - AxisMin) * BinScale), 0, BIN_COUNT - 1)
		buffer.writeu32(BinCountsBuf, Bin * 4, buffer.readu32(BinCountsBuf, Bin * 4) + 1)
		const BOff, BB = Slot * BOUNDS_STRIDE, Bin * 24
		for Off = 0, 8, 4 do
			buffer.writef32(BinBoundsBuf, BB + Off, math.min(buffer.readf32(BinBoundsBuf, BB + Off), buffer.readf32(BoundsBuf, BOff + Off)))
			buffer.writef32(BinBoundsBuf, BB + 12 + Off, math.max(buffer.readf32(BinBoundsBuf, BB + 12 + Off), buffer.readf32(BoundsBuf, BOff + 12 + Off)))
		end
	end

	local LMinX, LMinY, LMinZ, LMaxX, LMaxY, LMaxZ, LCount = math.huge, math.huge, math.huge, -math.huge, -math.huge, -math.huge, 0
	for Plane = 1, BIN_COUNT - 1 do
		const BB = (Plane - 1) * 24
		LMinX, LMinY, LMinZ = math.min(LMinX, buffer.readf32(BinBoundsBuf, BB)), math.min(LMinY, buffer.readf32(BinBoundsBuf, BB + 4)), math.min(LMinZ, buffer.readf32(BinBoundsBuf, BB + 8))
		LMaxX, LMaxY, LMaxZ = math.max(LMaxX, buffer.readf32(BinBoundsBuf, BB + 12)), math.max(LMaxY, buffer.readf32(BinBoundsBuf, BB + 16)), math.max(LMaxZ, buffer.readf32(BinBoundsBuf, BB + 20))
		LCount += buffer.readu32(BinCountsBuf, (Plane - 1) * 4)
		buffer.writeu32(LeftCountsBuf, Plane * 4, LCount)
		const DX, DY, DZ = LMaxX - LMinX, LMaxY - LMinY, LMaxZ - LMinZ
		buffer.writef64(LeftAreasBuf, Plane * 8, if LCount > 0 then (DX * DY + DY * DZ + DZ * DX) else 0)
	end

	local RMinX, RMinY, RMinZ, RMaxX, RMaxY, RMaxZ, RCount = math.huge, math.huge, math.huge, -math.huge, -math.huge, -math.huge, 0
	local BestCost, BestPlane = math.huge, -1
	for Plane = BIN_COUNT - 1, 1, -1 do
		const BB = Plane * 24
		RMinX, RMinY, RMinZ = math.min(RMinX, buffer.readf32(BinBoundsBuf, BB)), math.min(RMinY, buffer.readf32(BinBoundsBuf, BB + 4)), math.min(RMinZ, buffer.readf32(BinBoundsBuf, BB + 8))
		RMaxX, RMaxY, RMaxZ = math.max(RMaxX, buffer.readf32(BinBoundsBuf, BB + 12)), math.max(RMaxY, buffer.readf32(BinBoundsBuf, BB + 16)), math.max(RMaxZ, buffer.readf32(BinBoundsBuf, BB + 20))
		RCount += buffer.readu32(BinCountsBuf, Plane * 4)
		const LC = buffer.readu32(LeftCountsBuf, Plane * 4)
		if LC > 0 and RCount > 0 then
			const RDX, RDY, RDZ = RMaxX - RMinX, RMaxY - RMinY, RMaxZ - RMinZ
			const Cost = buffer.readf64(LeftAreasBuf, Plane * 8) * LC + (RDX * RDY + RDY * RDZ + RDZ * RDX) * RCount
			if Cost < BestCost then BestCost, BestPlane = Cost, Plane end
		end
	end
	if BestPlane <= 0 then return Start + Count // 2 end

	local I, J = Start, End - 1
	while I <= J do
		const Slot = buffer.readu32(OrderBuf, I * 4)
		const Bin = math.clamp(math.floor((buffer.readf32(CentroidsBuf, Slot * CENTROID_STRIDE + AxisOff) - AxisMin) * BinScale), 0, BIN_COUNT - 1)
		if Bin < BestPlane then
			I += 1
		else
			buffer.writeu32(OrderBuf, I * 4, buffer.readu32(OrderBuf, J * 4))
			buffer.writeu32(OrderBuf, J * 4, Slot)
			J -= 1
		end
	end
	return if I > Start and I < End then I else (Start + Count // 2)
end

function TriangleBvhHelper.BuildFlatBuffers(TriCount: number): (buffer, buffer, number, Vector3, Vector3)
	const NodesOut = buffer.create(math.max(1, TriCount * 2) * NODE_STRIDE)
	const TrisOut = buffer.create(TriCount * TRI_STRIDE)
	local NodeCount, StackTop = 1, 1
	buffer.writeu32(BuildStackBuf, 0, 0); buffer.writeu32(BuildStackBuf, 4, 0); buffer.writeu32(BuildStackBuf, 8, TriCount); buffer.writeu32(BuildStackBuf, 12, 0)

	while StackTop > 0 do
		StackTop -= 1
		const SOff = StackTop * 16
		const NodeIdx, Start, End, Depth = buffer.readu32(BuildStackBuf, SOff), buffer.readu32(BuildStackBuf, SOff + 4), buffer.readu32(BuildStackBuf, SOff + 8), buffer.readu32(BuildStackBuf, SOff + 12)
		const Count = End - Start

		local MinX, MinY, MinZ, MaxX, MaxY, MaxZ = math.huge, math.huge, math.huge, -math.huge, -math.huge, -math.huge
		local CMinX, CMinY, CMinZ, CMaxX, CMaxY, CMaxZ = math.huge, math.huge, math.huge, -math.huge, -math.huge, -math.huge
		for K = Start, End - 1 do
			const Slot = buffer.readu32(OrderBuf, K * 4)
			const BOff, COff = Slot * BOUNDS_STRIDE, Slot * CENTROID_STRIDE
			MinX, MinY, MinZ = math.min(MinX, buffer.readf32(BoundsBuf, BOff)), math.min(MinY, buffer.readf32(BoundsBuf, BOff + 4)), math.min(MinZ, buffer.readf32(BoundsBuf, BOff + 8))
			MaxX, MaxY, MaxZ = math.max(MaxX, buffer.readf32(BoundsBuf, BOff + 12)), math.max(MaxY, buffer.readf32(BoundsBuf, BOff + 16)), math.max(MaxZ, buffer.readf32(BoundsBuf, BOff + 20))
			const CX, CY, CZ = buffer.readf32(CentroidsBuf, COff), buffer.readf32(CentroidsBuf, COff + 4), buffer.readf32(CentroidsBuf, COff + 8)
			CMinX, CMaxX, CMinY, CMaxY, CMinZ, CMaxZ = math.min(CMinX, CX), math.max(CMaxX, CX), math.min(CMinY, CY), math.max(CMaxY, CY), math.min(CMinZ, CZ), math.max(CMaxZ, CZ)
		end

		const NodeOff = NodeIdx * NODE_STRIDE
		buffer.writef32(NodesOut, NodeOff, MinX); buffer.writef32(NodesOut, NodeOff + 4, MinY); buffer.writef32(NodesOut, NodeOff + 8, MinZ)
		buffer.writef32(NodesOut, NodeOff + 16, MaxX); buffer.writef32(NodesOut, NodeOff + 20, MaxY); buffer.writef32(NodesOut, NodeOff + 24, MaxZ)

		const ExtX, ExtY, ExtZ = CMaxX - CMinX, CMaxY - CMinY, CMaxZ - CMinZ
		local Axis, Extent, AxisMin = 0, ExtX, CMinX
		if ExtY > Extent then Axis, Extent, AxisMin = 1, ExtY, CMinY end
		if ExtZ > Extent then Axis, Extent, AxisMin = 2, ExtZ, CMinZ end

		local Mid = -1 :: number
		if Count > MAX_TRIS_PER_LEAF and Depth < MAX_BUILD_DEPTH and StackTop + 2 <= STACK_CAPACITY then
			Mid = if Extent < 1e-6 then (Start + Count // 2) else partitionSahBins(Start, End, Count, Axis, AxisMin, Extent)
		end

		if Mid <= Start or Mid >= End then
			buffer.writeu32(NodesOut, NodeOff + 12, Start)
			buffer.writeu32(NodesOut, NodeOff + 28, Count)
		else
			const LeftIdx, RightIdx = NodeCount, NodeCount + 1
			NodeCount += 2
			buffer.writeu32(NodesOut, NodeOff + 12, LeftIdx)
			buffer.writeu32(NodesOut, NodeOff + 28, 0)
			const ROff, LOff = StackTop * 16, (StackTop + 1) * 16
			buffer.writeu32(BuildStackBuf, ROff, RightIdx); buffer.writeu32(BuildStackBuf, ROff + 4, Mid); buffer.writeu32(BuildStackBuf, ROff + 8, End); buffer.writeu32(BuildStackBuf, ROff + 12, Depth + 1)
			buffer.writeu32(BuildStackBuf, LOff, LeftIdx); buffer.writeu32(BuildStackBuf, LOff + 4, Start); buffer.writeu32(BuildStackBuf, LOff + 8, Mid); buffer.writeu32(BuildStackBuf, LOff + 12, Depth + 1)
			StackTop += 2
		end
	end

	for OutIdx = 0, TriCount - 1 do
		buffer.copy(TrisOut, OutIdx * TRI_STRIDE, RawTrisBuf, buffer.readu32(OrderBuf, OutIdx * 4) * TRI_STRIDE, TRI_STRIDE)
	end
	const RootMin = Vector3.new(buffer.readf32(NodesOut, 0), buffer.readf32(NodesOut, 4), buffer.readf32(NodesOut, 8))
	const RootMax = Vector3.new(buffer.readf32(NodesOut, 16), buffer.readf32(NodesOut, 20), buffer.readf32(NodesOut, 24))
	return NodesOut, TrisOut, NodeCount, RootMin, RootMax
end

return TriangleBvhHelper
