--!strict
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
const TRI_STRIDE, META_STRIDE, NODE_STRIDE = 36, 36, 32
const FACE_STRIDE = 40 :: number

const SETTINGS_STRIDE = EcsConfigs.SettingsStride :: number
const POSITION_STRIDE = EcsConfigs.PositionStride :: number
const DIRECTION_STRIDE = EcsConfigs.DirectionStride :: number
const SIZE_STRIDE = EcsConfigs.SizeStride :: number
const RENDER_MASK = SettingsComponent.RenderMask :: number
const IS_AABB_MASK = SettingsComponent.IsAabbMask :: number
const SHAPE_ID_OFFSET = SettingsComponent.ShapeIdBitOffset :: number
const MAX_SHAPE_ID = SettingsComponent.MaxShapeId :: number
const ShapeTable = VerticeFile.ShapeData
const DefaultShape = ShapeTable[0]

local ScratchTriCapacity = 0 :: number
local RawTrisBuf, TriMetaBuf, OrderBuf = buffer.create(0), buffer.create(0), buffer.create(0)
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
	TriMetaBuf = buffer.create(NewCap * META_STRIDE)
	OrderBuf = buffer.create(NewCap * 4)
end

function TriangleBvhHelper.GetRetainedScratchBytes(): number
	return buffer.len(RawTrisBuf) + buffer.len(TriMetaBuf) + buffer.len(OrderBuf)
end

function TriangleBvhHelper.WriteScratchTriangle(
	Slot: number,
	Ax: number, Ay: number, Az: number,
	Bx: number, By: number, Bz: number,
	Cx: number, Cy: number, Cz: number
)
	const E1x, E1y, E1z = Bx - Ax, By - Ay, Bz - Az
	const E2x, E2y, E2z = Cx - Ax, Cy - Ay, Cz - Az
	const TOff = Slot * TRI_STRIDE
	buffer.writef32(RawTrisBuf, TOff, Ax); buffer.writef32(RawTrisBuf, TOff + 4, Ay); buffer.writef32(RawTrisBuf, TOff + 8, Az)
	buffer.writef32(RawTrisBuf, TOff + 12, E1x); buffer.writef32(RawTrisBuf, TOff + 16, E1y); buffer.writef32(RawTrisBuf, TOff + 20, E1z)
	buffer.writef32(RawTrisBuf, TOff + 24, E2x); buffer.writef32(RawTrisBuf, TOff + 28, E2y); buffer.writef32(RawTrisBuf, TOff + 32, E2z)

	-- Interleaved 36B metadata: [MinX,MinY,MinZ, MaxX,MaxY,MaxZ, CX,CY,CZ] (co-located in 1 cache line)
	const MOff = Slot * META_STRIDE
	buffer.writef32(TriMetaBuf, MOff, math.min(Ax, Bx, Cx)); buffer.writef32(TriMetaBuf, MOff + 4, math.min(Ay, By, Cy)); buffer.writef32(TriMetaBuf, MOff + 8, math.min(Az, Bz, Cz))
	buffer.writef32(TriMetaBuf, MOff + 12, math.max(Ax, Bx, Cx)); buffer.writef32(TriMetaBuf, MOff + 16, math.max(Ay, By, Cy)); buffer.writef32(TriMetaBuf, MOff + 20, math.max(Az, Bz, Cz))
	buffer.writef32(TriMetaBuf, MOff + 24, (Ax + Bx + Cx) * (1 / 3))
	buffer.writef32(TriMetaBuf, MOff + 28, (Ay + By + Cy) * (1 / 3))
	buffer.writef32(TriMetaBuf, MOff + 32, (Az + Bz + Cz) * (1 / 3))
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
		EstimatedTris += (ShapeTable[ShapeId] or DefaultShape).FaceCount * 2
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
		const PosOff = Idx * POSITION_STRIDE
		const PX, PY, PZ = buffer.readf32(PosBuf, PosOff), buffer.readf32(PosBuf, PosOff + 4), buffer.readf32(PosBuf, PosOff + 8)
		const ShapeMesh = ShapeTable[bit32.band(bit32.rshift(Settings, SHAPE_ID_OFFSET), MAX_SHAPE_ID)] or DefaultShape
		const VertBuf, VertEnd = ShapeMesh.VertexBuffer, (ShapeMesh.VertexCount - 1) * 12

		if bit32.btest(Settings, IS_AABB_MASK) then
			for VOff = 0, VertEnd, 12 do
				buffer.writef32(WorldVertsScratch, VOff, PX + HX * buffer.readf32(VertBuf, VOff))
				buffer.writef32(WorldVertsScratch, VOff + 4, PY + HY * buffer.readf32(VertBuf, VOff + 4))
				buffer.writef32(WorldVertsScratch, VOff + 8, PZ - HZ * buffer.readf32(VertBuf, VOff + 8))
			end
		else
			const DirOff = Idx * DIRECTION_STRIDE
			const RX, RY, RZ = buffer.readf32(DirBuf, DirOff) * HX, buffer.readf32(DirBuf, DirOff + 4) * HX, buffer.readf32(DirBuf, DirOff + 8) * HX
			const UX, UY, UZ = buffer.readf32(DirBuf, DirOff + 12) * HY, buffer.readf32(DirBuf, DirOff + 16) * HY, buffer.readf32(DirBuf, DirOff + 20) * HY
			const LX, LY, LZ = buffer.readf32(DirBuf, DirOff + 24) * HZ, buffer.readf32(DirBuf, DirOff + 28) * HZ, buffer.readf32(DirBuf, DirOff + 32) * HZ
			for VOff = 0, VertEnd, 12 do
				const LVx, LVy, LVz = buffer.readf32(VertBuf, VOff), buffer.readf32(VertBuf, VOff + 4), buffer.readf32(VertBuf, VOff + 8)
				buffer.writef32(WorldVertsScratch, VOff, PX + RX * LVx + UX * LVy + LX * LVz)
				buffer.writef32(WorldVertsScratch, VOff + 4, PY + RY * LVx + UY * LVy + LY * LVz)
				buffer.writef32(WorldVertsScratch, VOff + 8, PZ + RZ * LVx + UZ * LVy + LZ * LVz)
			end
		end

		const FaceBuf, FaceEnd = ShapeMesh.FaceBuffer, (ShapeMesh.FaceCount - 1) * FACE_STRIDE
		for FOff = 0, FaceEnd, FACE_STRIDE do
			const O0, O1 = buffer.readi16(FaceBuf, FOff), buffer.readi16(FaceBuf, FOff + 2)
			const O2, O3 = buffer.readi16(FaceBuf, FOff + 4), buffer.readi16(FaceBuf, FOff + 6)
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

	const BinScale, CentAxisOff = BIN_COUNT / Extent, 24 + Axis * 4
	const Meta, Order = TriMetaBuf, OrderBuf
	for K = Start, End - 1 do
		const MOff = buffer.readu32(Order, K * 4) * META_STRIDE
		const Bin = math.clamp(math.floor((buffer.readf32(Meta, MOff + CentAxisOff) - AxisMin) * BinScale), 0, BIN_COUNT - 1)
		const B4 = Bin * 4
		buffer.writeu32(BinCountsBuf, B4, buffer.readu32(BinCountsBuf, B4) + 1)
		const BB = Bin * 24
		buffer.writef32(BinBoundsBuf, BB, math.min(buffer.readf32(BinBoundsBuf, BB), buffer.readf32(Meta, MOff)))
		buffer.writef32(BinBoundsBuf, BB + 4, math.min(buffer.readf32(BinBoundsBuf, BB + 4), buffer.readf32(Meta, MOff + 4)))
		buffer.writef32(BinBoundsBuf, BB + 8, math.min(buffer.readf32(BinBoundsBuf, BB + 8), buffer.readf32(Meta, MOff + 8)))
		buffer.writef32(BinBoundsBuf, BB + 12, math.max(buffer.readf32(BinBoundsBuf, BB + 12), buffer.readf32(Meta, MOff + 12)))
		buffer.writef32(BinBoundsBuf, BB + 16, math.max(buffer.readf32(BinBoundsBuf, BB + 16), buffer.readf32(Meta, MOff + 16)))
		buffer.writef32(BinBoundsBuf, BB + 20, math.max(buffer.readf32(BinBoundsBuf, BB + 20), buffer.readf32(Meta, MOff + 20)))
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
		const Slot = buffer.readu32(Order, I * 4)
		const Bin = math.clamp(math.floor((buffer.readf32(Meta, Slot * META_STRIDE + CentAxisOff) - AxisMin) * BinScale), 0, BIN_COUNT - 1)
		if Bin < BestPlane then
			I += 1
		else
			buffer.writeu32(Order, I * 4, buffer.readu32(Order, J * 4))
			buffer.writeu32(Order, J * 4, Slot)
			J -= 1
		end
	end
	return if I > Start and I < End then I else (Start + Count // 2)
end

function TriangleBvhHelper.BuildFlatBuffers(TriCount: number): (buffer, buffer, number, Vector3, Vector3)
	const NodesOut = buffer.create(math.max(1, TriCount * 2) * NODE_STRIDE)
	const TrisOut = buffer.create(TriCount * TRI_STRIDE)
	const Meta, Order = TriMetaBuf, OrderBuf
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
			const MOff = buffer.readu32(Order, K * 4) * META_STRIDE
			MinX, MinY, MinZ = math.min(MinX, buffer.readf32(Meta, MOff)), math.min(MinY, buffer.readf32(Meta, MOff + 4)), math.min(MinZ, buffer.readf32(Meta, MOff + 8))
			MaxX, MaxY, MaxZ = math.max(MaxX, buffer.readf32(Meta, MOff + 12)), math.max(MaxY, buffer.readf32(Meta, MOff + 16)), math.max(MaxZ, buffer.readf32(Meta, MOff + 20))
			const CX, CY, CZ = buffer.readf32(Meta, MOff + 24), buffer.readf32(Meta, MOff + 28), buffer.readf32(Meta, MOff + 32)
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
		buffer.copy(TrisOut, OutIdx * TRI_STRIDE, RawTrisBuf, buffer.readu32(Order, OutIdx * 4) * TRI_STRIDE, TRI_STRIDE)
	end
	const ExactNodeBytes = NodeCount * NODE_STRIDE :: number
	local TrimmedNodes = NodesOut
	if ExactNodeBytes < buffer.len(NodesOut) then
		TrimmedNodes = buffer.create(ExactNodeBytes)
		buffer.copy(TrimmedNodes, 0, NodesOut, 0, ExactNodeBytes)
	end
	const RootMin = Vector3.new(buffer.readf32(TrimmedNodes, 0), buffer.readf32(TrimmedNodes, 4), buffer.readf32(TrimmedNodes, 8))
	const RootMax = Vector3.new(buffer.readf32(TrimmedNodes, 16), buffer.readf32(TrimmedNodes, 20), buffer.readf32(TrimmedNodes, 24))
	const EmptyScratch = buffer.create(0)
	RawTrisBuf, TriMetaBuf, OrderBuf = EmptyScratch, EmptyScratch, EmptyScratch
	ScratchTriCapacity = 0
	return TrimmedNodes, TrisOut, NodeCount, RootMin, RootMax
end

return TriangleBvhHelper
