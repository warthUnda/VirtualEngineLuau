--!strict
--!optimize 2

-- Imports --
const RenderConfig = require(script.Parent.Parent.Parent.Parent:WaitForChild("Configs"):WaitForChild("RenderConfig"))

-- Settings --
const Config = RenderConfig :: any
const MAX_LEAF_ITEMS = math.max(1, Config.BvhMaxLeafItems or 4) :: number
const BIN_COUNT = math.max(4, Config.BvhBinCount or 16) :: number
const TRAVERSAL_COST = (Config.BvhTraversalCost or 1) :: number
const MAX_DEPTH = 48 :: number
const STACK_SIZE = 256 :: number

const NODE_STRIDE = 32 :: number
const NODE_FIRST = 12 :: number
const NODE_MAX = 16 :: number
const NODE_COUNT = 28 :: number
const NODE_AXIS = 30 :: number
const BOUNDS_STRIDE = 24 :: number
const BOUNDS_MAX = 12 :: number
const CENTROID_STRIDE = 12 :: number
const META_STRIDE = 40 :: number -- 24B Bounds + 12B Centroid + 4B ItemId (co-located per item)

export type TreeData = {
	Capacity: number, ItemCount: number, NodeCount: number,
	Nodes: buffer, Bounds: buffer, Ids: buffer,
	BuiltCost: number, CurrentCost: number,
}

-- Variables --
const BuildStack = table.create(STACK_SIZE * 4, 0) :: { number }
const CentroidBounds = table.create(6, 0) :: { number }
const BinCount = table.create(BIN_COUNT, 0) :: { number }
const BinMin = table.create(BIN_COUNT * 3, 0) :: { number }
const BinMax = table.create(BIN_COUNT * 3, 0) :: { number }
const LeftCount = table.create(BIN_COUNT, 0) :: { number }
const LeftArea = table.create(BIN_COUNT, 0) :: { number }

local MetaCap = 0 :: number
local BuildMetaBuf = buffer.create(0) :: buffer
local BuildOrderBuf = buffer.create(0) :: buffer

local BvhBuildHelper = {}

-- Functions --

function BvhBuildHelper.GetRetainedScratchBytes(): number
	return buffer.len(BuildMetaBuf) + buffer.len(BuildOrderBuf)
end

local function halfArea(DX: number, DY: number, DZ: number): number
	return DX * DY + DY * DZ + DZ * DX
end

local function packBuildMeta(Tree: TreeData, Count: number): (buffer, buffer)
	if Count > MetaCap then
		const NextCap = math.max(64, Count) :: number
		MetaCap = NextCap
		BuildMetaBuf = buffer.create(NextCap * META_STRIDE)
		BuildOrderBuf = buffer.create(NextCap * 4)
	end
	const Meta, Order = BuildMetaBuf, BuildOrderBuf
	const Bounds, Ids = Tree.Bounds, Tree.Ids
	for K = 0, Count - 1 do
		const MOff, BOff = K * META_STRIDE, K * BOUNDS_STRIDE
		const MinX, MinY, MinZ = buffer.readf32(Bounds, BOff), buffer.readf32(Bounds, BOff + 4), buffer.readf32(Bounds, BOff + 8)
		const MaxX, MaxY, MaxZ = buffer.readf32(Bounds, BOff + 12), buffer.readf32(Bounds, BOff + 16), buffer.readf32(Bounds, BOff + 20)
		buffer.writef32(Meta, MOff, MinX); buffer.writef32(Meta, MOff + 4, MinY); buffer.writef32(Meta, MOff + 8, MinZ)
		buffer.writef32(Meta, MOff + 12, MaxX); buffer.writef32(Meta, MOff + 16, MaxY); buffer.writef32(Meta, MOff + 20, MaxZ)
		buffer.writef32(Meta, MOff + 24, (MinX + MaxX) * 0.5)
		buffer.writef32(Meta, MOff + 28, (MinY + MaxY) * 0.5)
		buffer.writef32(Meta, MOff + 32, (MinZ + MaxZ) * 0.5)
		buffer.writeu32(Meta, MOff + 36, buffer.readu32(Ids, K * 4))
		buffer.writeu32(Order, K * 4, K)
	end
	return Meta, Order
end

local function unpackBuildMeta(Tree: TreeData, Meta: buffer, Order: buffer, Count: number)
	const Bounds, Ids = Tree.Bounds, Tree.Ids
	for K = 0, Count - 1 do
		const MOff = buffer.readu32(Order, K * 4) * META_STRIDE :: number
		buffer.copy(Bounds, K * BOUNDS_STRIDE, Meta, MOff, BOUNDS_STRIDE)
		buffer.writeu32(Ids, K * 4, buffer.readu32(Meta, MOff + 36))
	end
end

local function chooseSplit(Nodes: buffer, Order: buffer, Meta: buffer, NodeIdx: number, Start: number, End: number, Depth: number): (number, number)
	const Count = End - Start :: number
	const ExtX = CentroidBounds[4] - CentroidBounds[1] :: number
	const ExtY = CentroidBounds[5] - CentroidBounds[2] :: number
	const ExtZ = CentroidBounds[6] - CentroidBounds[3] :: number

	local Axis, Extent = 0, ExtX
	if ExtY > Extent then
		Axis, Extent = 1, ExtY
	end
	if ExtZ > Extent then
		Axis, Extent = 2, ExtZ
	end

	if Depth >= MAX_DEPTH or Extent < 1e-6 then
		return if Count <= MAX_LEAF_ITEMS then -1 else Start + Count // 2, Axis
	end

	const CentroidMin = CentroidBounds[Axis + 1] :: number
	const BinScale = BIN_COUNT / Extent :: number
	const CentAxisOff = 24 + Axis * 4 :: number

	for Bin = 1, BIN_COUNT do
		BinCount[Bin] = 0
		const Base = (Bin - 1) * 3 :: number
		BinMin[Base + 1], BinMin[Base + 2], BinMin[Base + 3] = math.huge, math.huge, math.huge
		BinMax[Base + 1], BinMax[Base + 2], BinMax[Base + 3] = -math.huge, -math.huge, -math.huge
	end

	for K = Start, End - 1 do
		const MOff = buffer.readu32(Order, K * 4) * META_STRIDE :: number
		const Centroid = buffer.readf32(Meta, MOff + CentAxisOff) :: number
		const Bin = math.min(BIN_COUNT - 1, math.floor((Centroid - CentroidMin) * BinScale)) :: number
		BinCount[Bin + 1] += 1
		const Base = Bin * 3 :: number
		BinMin[Base + 1] = math.min(BinMin[Base + 1], buffer.readf32(Meta, MOff))
		BinMin[Base + 2] = math.min(BinMin[Base + 2], buffer.readf32(Meta, MOff + 4))
		BinMin[Base + 3] = math.min(BinMin[Base + 3], buffer.readf32(Meta, MOff + 8))
		BinMax[Base + 1] = math.max(BinMax[Base + 1], buffer.readf32(Meta, MOff + BOUNDS_MAX))
		BinMax[Base + 2] = math.max(BinMax[Base + 2], buffer.readf32(Meta, MOff + BOUNDS_MAX + 4))
		BinMax[Base + 3] = math.max(BinMax[Base + 3], buffer.readf32(Meta, MOff + BOUNDS_MAX + 8))
	end

	local LMinX, LMinY, LMinZ = math.huge, math.huge, math.huge
	local LMaxX, LMaxY, LMaxZ = -math.huge, -math.huge, -math.huge
	local LCount = 0 :: number
	for Plane = 1, BIN_COUNT - 1 do
		const Base = (Plane - 1) * 3 :: number
		LMinX, LMinY, LMinZ = math.min(LMinX, BinMin[Base + 1]), math.min(LMinY, BinMin[Base + 2]), math.min(LMinZ, BinMin[Base + 3])
		LMaxX, LMaxY, LMaxZ = math.max(LMaxX, BinMax[Base + 1]), math.max(LMaxY, BinMax[Base + 2]), math.max(LMaxZ, BinMax[Base + 3])
		LCount += BinCount[Plane]
		LeftCount[Plane] = LCount
		LeftArea[Plane] = if LCount > 0 then halfArea(LMaxX - LMinX, LMaxY - LMinY, LMaxZ - LMinZ) else 0
	end

	local BestCost, BestPlane = math.huge, -1
	local RMinX, RMinY, RMinZ = math.huge, math.huge, math.huge
	local RMaxX, RMaxY, RMaxZ = -math.huge, -math.huge, -math.huge
	local RCount = 0 :: number
	for Plane = BIN_COUNT - 1, 1, -1 do
		const Base = Plane * 3 :: number
		RMinX, RMinY, RMinZ = math.min(RMinX, BinMin[Base + 1]), math.min(RMinY, BinMin[Base + 2]), math.min(RMinZ, BinMin[Base + 3])
		RMaxX, RMaxY, RMaxZ = math.max(RMaxX, BinMax[Base + 1]), math.max(RMaxY, BinMax[Base + 2]), math.max(RMaxZ, BinMax[Base + 3])
		RCount += BinCount[Plane + 1]
		if RCount > 0 and LeftCount[Plane] > 0 then
			const Cost = LeftArea[Plane] * LeftCount[Plane] + halfArea(RMaxX - RMinX, RMaxY - RMinY, RMaxZ - RMinZ) * RCount
			if Cost < BestCost then
				BestCost, BestPlane = Cost, Plane
			end
		end
	end

	if BestPlane < 0 then
		return if Count <= MAX_LEAF_ITEMS then -1 else Start + Count // 2, Axis
	end
	if Count <= MAX_LEAF_ITEMS then
		const NodeOff = NodeIdx * NODE_STRIDE :: number
		const ParentArea = math.max(
			halfArea(
				buffer.readf32(Nodes, NodeOff + NODE_MAX) - buffer.readf32(Nodes, NodeOff),
				buffer.readf32(Nodes, NodeOff + NODE_MAX + 4) - buffer.readf32(Nodes, NodeOff + 4),
				buffer.readf32(Nodes, NodeOff + NODE_MAX + 8) - buffer.readf32(Nodes, NodeOff + 8)
			),
			1e-9
		)
		if TRAVERSAL_COST + BestCost / ParentArea >= Count then
			return -1, Axis
		end
	end

	local I, J = Start, End - 1
	while I <= J do
		const Slot = buffer.readu32(Order, I * 4) :: number
		const Centroid = buffer.readf32(Meta, Slot * META_STRIDE + CentAxisOff) :: number
		if math.min(BIN_COUNT - 1, math.floor((Centroid - CentroidMin) * BinScale)) < BestPlane then
			I += 1
		else
			buffer.writeu32(Order, I * 4, buffer.readu32(Order, J * 4))
			buffer.writeu32(Order, J * 4, Slot)
			J -= 1
		end
	end
	return if I == Start or I == End then Start + Count // 2 else I, Axis
end

--[=[
	Computes the normalized SAH traversal cost of `Tree`.
]=]
function BvhBuildHelper.MeasureCost(Tree: TreeData): number
	if Tree.NodeCount == 0 then
		return 0
	end
	const Nodes = Tree.Nodes
	local Total = 0 :: number
	for NodeIdx = 0, Tree.NodeCount - 1 do
		const Off = NodeIdx * NODE_STRIDE :: number
		const Area = halfArea(
			buffer.readf32(Nodes, Off + NODE_MAX) - buffer.readf32(Nodes, Off),
			buffer.readf32(Nodes, Off + NODE_MAX + 4) - buffer.readf32(Nodes, Off + 4),
			buffer.readf32(Nodes, Off + NODE_MAX + 8) - buffer.readf32(Nodes, Off + 8)
		)
		const Count = buffer.readu16(Nodes, Off + NODE_COUNT) :: number
		Total += if Count > 0 then Area * Count else Area * TRAVERSAL_COST
	end
	const RootArea = math.max(
		halfArea(
			buffer.readf32(Nodes, NODE_MAX) - buffer.readf32(Nodes, 0),
			buffer.readf32(Nodes, NODE_MAX + 4) - buffer.readf32(Nodes, 4),
			buffer.readf32(Nodes, NODE_MAX + 8) - buffer.readf32(Nodes, 8)
		),
		1e-9
	)
	return Total / RootArea
end

--[=[
	Builds a binned SAH BVH and permutes item `Bounds`, `Centroids`, and `Ids` into leaf order.
]=]
function BvhBuildHelper.Build(Tree: TreeData)
	const Count = Tree.ItemCount :: number
	if Count == 0 then
		Tree.NodeCount, Tree.BuiltCost, Tree.CurrentCost = 0, 0, 0
		return
	end

	const Nodes = buffer.create(math.max(1, Count * 2) * NODE_STRIDE)
	const Meta, Order = packBuildMeta(Tree, Count)

	Tree.NodeCount = 1
	local Top = 1 :: number
	BuildStack[1], BuildStack[2], BuildStack[3], BuildStack[4] = 0, 0, Count, 0

	while Top > 0 do
		const Frame = (Top - 1) * 4 :: number
		const NodeIdx, Start, End, Depth =
			BuildStack[Frame + 1], BuildStack[Frame + 2], BuildStack[Frame + 3], BuildStack[Frame + 4]
		Top -= 1

		local MinX, MinY, MinZ = math.huge, math.huge, math.huge
		local MaxX, MaxY, MaxZ = -math.huge, -math.huge, -math.huge
		local CMinX, CMinY, CMinZ = math.huge, math.huge, math.huge
		local CMaxX, CMaxY, CMaxZ = -math.huge, -math.huge, -math.huge
		for K = Start, End - 1 do
			const MOff = buffer.readu32(Order, K * 4) * META_STRIDE :: number
			MinX, MinY, MinZ = math.min(MinX, buffer.readf32(Meta, MOff)), math.min(MinY, buffer.readf32(Meta, MOff + 4)), math.min(MinZ, buffer.readf32(Meta, MOff + 8))
			MaxX, MaxY, MaxZ = math.max(MaxX, buffer.readf32(Meta, MOff + BOUNDS_MAX)), math.max(MaxY, buffer.readf32(Meta, MOff + BOUNDS_MAX + 4)), math.max(MaxZ, buffer.readf32(Meta, MOff + BOUNDS_MAX + 8))
			const CX, CY, CZ = buffer.readf32(Meta, MOff + 24), buffer.readf32(Meta, MOff + 28), buffer.readf32(Meta, MOff + 32)
			CMinX, CMaxX = math.min(CMinX, CX), math.max(CMaxX, CX)
			CMinY, CMaxY = math.min(CMinY, CY), math.max(CMaxY, CY)
			CMinZ, CMaxZ = math.min(CMinZ, CZ), math.max(CMaxZ, CZ)
		end

		const Off = NodeIdx * NODE_STRIDE :: number
		buffer.writef32(Nodes, Off, MinX)
		buffer.writef32(Nodes, Off + 4, MinY)
		buffer.writef32(Nodes, Off + 8, MinZ)
		buffer.writef32(Nodes, Off + NODE_MAX, MaxX)
		buffer.writef32(Nodes, Off + NODE_MAX + 4, MaxY)
		buffer.writef32(Nodes, Off + NODE_MAX + 8, MaxZ)

		CentroidBounds[1], CentroidBounds[2], CentroidBounds[3] = CMinX, CMinY, CMinZ
		CentroidBounds[4], CentroidBounds[5], CentroidBounds[6] = CMaxX, CMaxY, CMaxZ

		const ItemsHere = End - Start :: number
		local Mid, Axis = -1, 0
		if ItemsHere > 1 then
			Mid, Axis = chooseSplit(Nodes, Order, Meta, NodeIdx, Start, End, Depth)
		end

		if Mid < 0 then
			buffer.writeu32(Nodes, Off + NODE_FIRST, Start)
			buffer.writeu16(Nodes, Off + NODE_COUNT, ItemsHere)
			buffer.writeu16(Nodes, Off + NODE_AXIS, 0)
		else
			const Left = Tree.NodeCount :: number
			Tree.NodeCount = Left + 2
			buffer.writeu32(Nodes, Off + NODE_FIRST, Left)
			buffer.writeu16(Nodes, Off + NODE_COUNT, 0)
			buffer.writeu16(Nodes, Off + NODE_AXIS, Axis)
			const Next = Top * 4 :: number
			BuildStack[Next + 1], BuildStack[Next + 2], BuildStack[Next + 3], BuildStack[Next + 4] = Left + 1, Mid, End, Depth + 1
			BuildStack[Next + 5], BuildStack[Next + 6], BuildStack[Next + 7], BuildStack[Next + 8] = Left, Start, Mid, Depth + 1
			Top += 2
		end
	end

	const ExactBytes = Tree.NodeCount * NODE_STRIDE :: number
	if buffer.len(Tree.Nodes) == ExactBytes then
		buffer.copy(Tree.Nodes, 0, Nodes, 0, ExactBytes)
	elseif ExactBytes < buffer.len(Nodes) then
		const Trimmed = buffer.create(ExactBytes)
		buffer.copy(Trimmed, 0, Nodes, 0, ExactBytes)
		Tree.Nodes = Trimmed
	else
		Tree.Nodes = Nodes
	end

	unpackBuildMeta(Tree, Meta, Order, Count)
	const Empty = buffer.create(0)
	BuildMetaBuf, BuildOrderBuf, MetaCap = Empty, Empty, 0
	Tree.BuiltCost = BvhBuildHelper.MeasureCost(Tree)
	Tree.CurrentCost = Tree.BuiltCost
end

return BvhBuildHelper
