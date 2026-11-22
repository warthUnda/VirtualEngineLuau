--!strict
--!native
--!optimize 2

--[=[
	@class Bvh
	Bounding volume hierarchy over axis-aligned boxes. Everything lives in buffers, so there are no
	per-node tables and nothing for the GC to chase.

	How it's used:
	  1. Bvh.new(capacity) once
	  2. Bvh.AddItem for every box, then Bvh.Build
	  3. each frame, if things moved: Bvh.SetItemBounds + Bvh.Refit (and Bvh.Build again when
	     Bvh.ShouldRebuild says the tree got sloppy)
	  4. ask it questions with QueryFrustum / QueryAabb / Raycast

	Items have a "slot" (where they sit inside the tree) and an "id" (whatever number you gave
	AddItem, usually an entity index). Queries always hand back ids.
]=]

-- Libraries --
-- same trick as TileRasterizerMath: climb up from `script` so Luau LSP can resolve the path
-- Core -> Render -> Systems -> Shared, then down into Configs
const RenderConfig = require(script.Parent.Parent.Parent.Parent:WaitForChild("Configs"):WaitForChild("RenderConfig"))

-- Configs --
-- the Bvh* keys are optional. if they're not in RenderConfig the defaults after `or` get used.
const Config = RenderConfig :: any
const MAX_LEAF_ITEMS = math.max(1, Config.BvhMaxLeafItems or 4) :: number
const BIN_COUNT = math.max(4, Config.BvhBinCount or 16) :: number
const TRAVERSAL_COST = (Config.BvhTraversalCost or 1) :: number
const REBUILD_RATIO = (Config.BvhRebuildRatio or 1.5) :: number
const NEAR_CLIP = RenderConfig.RenderNearClip :: number
const FAR_CLIP = RenderConfig.RenderFarClip :: number

-- past this depth we stop being clever and just split by count
const MAX_DEPTH = 48
const STACK_SIZE = 256

-- Node layout (32 bytes):
--   0  min xyz (3 x f32)
--   12 first   (u32)  leaf: index into Order | inner: index of the left child (right child is left + 1)
--   16 max xyz (3 x f32)
--   28 count   (u16)  leaf: how many items | inner: 0
--   30 axis    (u16)  inner: axis we split on (0 x, 1 y, 2 z)
const NODE_STRIDE = 32
const NODE_FIRST = 12
const NODE_MAX = 16
const NODE_COUNT = 28
const NODE_AXIS = 30

-- item bounds are min xyz then max xyz, 24 bytes. centroids are just xyz, 12 bytes.
const BOUNDS_STRIDE = 24
const BOUNDS_MAX = 12
const CENTROID_STRIDE = 12

export type Tree = {
	Capacity: number,
	ItemCount: number,
	NodeCount: number,
	Nodes: buffer,
	Bounds: buffer, -- per slot
	Centroids: buffer, -- per slot
	Order: buffer, -- leaves point into this, it holds slot numbers
	Ids: buffer, -- per slot, the id the caller gave us
	BuiltCost: number,
	CurrentCost: number,
}

-- the bits of CameraFrame we care about. a full CameraFrame can be passed straight in.
export type Frustum = {
	Pos: vector,
	Right: vector,
	Up: vector,
	Look: vector,
	GuardBandX: number,
	GuardBandY: number,
}

export type Ray = {
	Origin: vector,
	Direction: vector,
}

-- called for each box the ray touches. `EnterDist` is how far along the ray the box starts.
-- return the real hit distance if you hit your thing, or nil if you didn't.
export type RayVisitor = (ItemId: number, EnterDist: number) -> number?

-- Scratch --
-- all of this gets reused so builds and queries never allocate
const BuildStack = table.create(STACK_SIZE * 4, 0) :: { number }
const TraversalStack = table.create(STACK_SIZE, 0) :: { number }
const TraversalDist = table.create(STACK_SIZE, 0) :: { number }

const CentroidBounds = table.create(6, 0) :: { number } -- minxyz, maxxyz of the centroids in the node being split
const BinCount = table.create(BIN_COUNT, 0) :: { number }
const BinMin = table.create(BIN_COUNT * 3, 0) :: { number }
const BinMax = table.create(BIN_COUNT * 3, 0) :: { number }
const LeftCount = table.create(BIN_COUNT, 0) :: { number }
const LeftArea = table.create(BIN_COUNT, 0) :: { number }

const RayScratch = {
	OriginX = 0,
	OriginY = 0,
	OriginZ = 0,
	InvX = 0,
	InvY = 0,
	InvZ = 0,
}

local Bvh = {}

-- Local Functions --

-- half the surface area of a box, the SAH only cares about ratios so the half is fine
local function halfArea(DX: number, DY: number, DZ: number): number
	return DX * DY + DY * DZ + DZ * DX
end

local function safeInverse(Value: number): number
	if math.abs(Value) < 1e-12 then
		return if Value < 0 then -1e12 else 1e12
	end
	return 1 / Value
end

-- total SAH-ish cost of the tree, divided by the root's area so it's comparable between frames.
-- it creeps up as objects wander away from where they were at build time.
local function measureCost(Tree: Tree): number
	if Tree.NodeCount == 0 then
		return 0
	end

	const Nodes = Tree.Nodes
	local Total = 0
	for NodeIdx = 0, Tree.NodeCount - 1 do
		const Off = NodeIdx * NODE_STRIDE
		const Area = halfArea(
			buffer.readf32(Nodes, Off + NODE_MAX) - buffer.readf32(Nodes, Off),
			buffer.readf32(Nodes, Off + NODE_MAX + 4) - buffer.readf32(Nodes, Off + 4),
			buffer.readf32(Nodes, Off + NODE_MAX + 8) - buffer.readf32(Nodes, Off + 8)
		)
		const Count = buffer.readu16(Nodes, Off + NODE_COUNT)
		Total += if Count > 0 then Area * Count else Area * TRAVERSAL_COST
	end

	const RootArea = math.max(halfArea(
		buffer.readf32(Nodes, NODE_MAX) - buffer.readf32(Nodes, 0),
		buffer.readf32(Nodes, NODE_MAX + 4) - buffer.readf32(Nodes, 4),
		buffer.readf32(Nodes, NODE_MAX + 8) - buffer.readf32(Nodes, 8)
	), 1e-9)
	return Total / RootArea
end

-- Decides how to split Order[Start, End) for the node at NodeIdx.
-- Returns (Mid, Axis). Mid < 0 means "don't split, make this a leaf".
-- When it does split, Order has already been partitioned so [Start, Mid) is the left half.
-- Expects CentroidBounds to be filled in for this node.
local function chooseSplit(Tree: Tree, NodeIdx: number, Start: number, End: number, Depth: number): (number, number)
	const Count = End - Start
	const ExtX = CentroidBounds[4] - CentroidBounds[1]
	const ExtY = CentroidBounds[5] - CentroidBounds[2]
	const ExtZ = CentroidBounds[6] - CentroidBounds[3]

	-- split along whichever way the centroids are spread out the most
	local Axis = 0
	local Extent = ExtX
	if ExtY > Extent then Axis, Extent = 1, ExtY end
	if ExtZ > Extent then Axis, Extent = 2, ExtZ end

	-- everything is stacked on one spot (or we're absurdly deep): no spatial split would help,
	-- so just cut the list in half
	if Depth >= MAX_DEPTH or Extent < 1e-6 then
		if Count <= MAX_LEAF_ITEMS then
			return -1, Axis
		end
		return Start + Count // 2, Axis
	end

	const Order, Bounds, Centroids = Tree.Order, Tree.Bounds, Tree.Centroids
	const CentroidMin = CentroidBounds[Axis + 1]
	const BinScale = BIN_COUNT / Extent
	const AxisOff = Axis * 4

	for Bin = 1, BIN_COUNT do
		BinCount[Bin] = 0
		const Base = (Bin - 1) * 3
		BinMin[Base + 1], BinMin[Base + 2], BinMin[Base + 3] = math.huge, math.huge, math.huge
		BinMax[Base + 1], BinMax[Base + 2], BinMax[Base + 3] = -math.huge, -math.huge, -math.huge
	end

	-- drop every item into a bin and grow that bin's box
	for K = Start, End - 1 do
		const Slot = buffer.readu32(Order, K * 4)
		const Centroid = buffer.readf32(Centroids, Slot * CENTROID_STRIDE + AxisOff)
		const Bin = math.min(BIN_COUNT - 1, math.floor((Centroid - CentroidMin) * BinScale))
		BinCount[Bin + 1] += 1

		const B = Slot * BOUNDS_STRIDE
		const Base = Bin * 3
		BinMin[Base + 1] = math.min(BinMin[Base + 1], buffer.readf32(Bounds, B))
		BinMin[Base + 2] = math.min(BinMin[Base + 2], buffer.readf32(Bounds, B + 4))
		BinMin[Base + 3] = math.min(BinMin[Base + 3], buffer.readf32(Bounds, B + 8))
		BinMax[Base + 1] = math.max(BinMax[Base + 1], buffer.readf32(Bounds, B + BOUNDS_MAX))
		BinMax[Base + 2] = math.max(BinMax[Base + 2], buffer.readf32(Bounds, B + BOUNDS_MAX + 4))
		BinMax[Base + 3] = math.max(BinMax[Base + 3], buffer.readf32(Bounds, B + BOUNDS_MAX + 8))
	end

	-- sweep left to right. "Plane" p sits between bin p-1 and bin p, so the left side is bins 0..p-1
	local LMinX, LMinY, LMinZ = math.huge, math.huge, math.huge
	local LMaxX, LMaxY, LMaxZ = -math.huge, -math.huge, -math.huge
	local LCount = 0
	for Plane = 1, BIN_COUNT - 1 do
		const Base = (Plane - 1) * 3
		LMinX = math.min(LMinX, BinMin[Base + 1])
		LMinY = math.min(LMinY, BinMin[Base + 2])
		LMinZ = math.min(LMinZ, BinMin[Base + 3])
		LMaxX = math.max(LMaxX, BinMax[Base + 1])
		LMaxY = math.max(LMaxY, BinMax[Base + 2])
		LMaxZ = math.max(LMaxZ, BinMax[Base + 3])
		LCount += BinCount[Plane]
		LeftCount[Plane] = LCount
		LeftArea[Plane] = if LCount > 0 then halfArea(LMaxX - LMinX, LMaxY - LMinY, LMaxZ - LMinZ) else 0
	end

	-- sweep right to left and price every plane
	local BestCost, BestPlane = math.huge, -1
	local RMinX, RMinY, RMinZ = math.huge, math.huge, math.huge
	local RMaxX, RMaxY, RMaxZ = -math.huge, -math.huge, -math.huge
	local RCount = 0
	for Plane = BIN_COUNT - 1, 1, -1 do
		const Base = Plane * 3
		RMinX = math.min(RMinX, BinMin[Base + 1])
		RMinY = math.min(RMinY, BinMin[Base + 2])
		RMinZ = math.min(RMinZ, BinMin[Base + 3])
		RMaxX = math.max(RMaxX, BinMax[Base + 1])
		RMaxY = math.max(RMaxY, BinMax[Base + 2])
		RMaxZ = math.max(RMaxZ, BinMax[Base + 3])
		RCount += BinCount[Plane + 1]

		-- a plane with nothing on one side isn't a split
		if RCount > 0 and LeftCount[Plane] > 0 then
			const Cost = LeftArea[Plane] * LeftCount[Plane] + halfArea(RMaxX - RMinX, RMaxY - RMinY, RMaxZ - RMinZ) * RCount
			if Cost < BestCost then
				BestCost, BestPlane = Cost, Plane
			end
		end
	end

	if BestPlane < 0 then
		-- shouldn't really happen, but if every bin lined up badly just halve it
		if Count <= MAX_LEAF_ITEMS then
			return -1, Axis
		end
		return Start + Count // 2, Axis
	end

	-- is splitting actually cheaper than just testing everything in one leaf?
	if Count <= MAX_LEAF_ITEMS then
		const NodeOff = NodeIdx * NODE_STRIDE
		const Nodes = Tree.Nodes
		const ParentArea = math.max(halfArea(
			buffer.readf32(Nodes, NodeOff + NODE_MAX) - buffer.readf32(Nodes, NodeOff),
			buffer.readf32(Nodes, NodeOff + NODE_MAX + 4) - buffer.readf32(Nodes, NodeOff + 4),
			buffer.readf32(Nodes, NodeOff + NODE_MAX + 8) - buffer.readf32(Nodes, NodeOff + 8)
		), 1e-9)
		if TRAVERSAL_COST + BestCost / ParentArea >= Count then
			return -1, Axis
		end
	end

	-- partition in place: everything below the plane goes to the front
	local I, J = Start, End - 1
	while I <= J do
		const Slot = buffer.readu32(Order, I * 4)
		const Centroid = buffer.readf32(Centroids, Slot * CENTROID_STRIDE + AxisOff)
		const Bin = math.min(BIN_COUNT - 1, math.floor((Centroid - CentroidMin) * BinScale))
		if Bin < BestPlane then
			I += 1
		else
			const Other = buffer.readu32(Order, J * 4)
			buffer.writeu32(Order, I * 4, Other)
			buffer.writeu32(Order, J * 4, Slot)
			J -= 1
		end
	end

	-- floats being floats, make sure neither side ended up empty
	if I == Start or I == End then
		return Start + Count // 2, Axis
	end
	return I, Axis
end

-- distance along the ray where it enters the box, or math.huge if it misses / starts too far away.
-- MinOff / MaxOff are where the box's min and max corners sit inside Buf, since nodes and
-- item bounds don't share a layout.
local function boxEnterDistance(Buf: buffer, MinOff: number, MaxOff: number, MaxDist: number): number
	const T1X = (buffer.readf32(Buf, MinOff) - RayScratch.OriginX) * RayScratch.InvX
	const T2X = (buffer.readf32(Buf, MaxOff) - RayScratch.OriginX) * RayScratch.InvX
	const T1Y = (buffer.readf32(Buf, MinOff + 4) - RayScratch.OriginY) * RayScratch.InvY
	const T2Y = (buffer.readf32(Buf, MaxOff + 4) - RayScratch.OriginY) * RayScratch.InvY
	const T1Z = (buffer.readf32(Buf, MinOff + 8) - RayScratch.OriginZ) * RayScratch.InvZ
	const T2Z = (buffer.readf32(Buf, MaxOff + 8) - RayScratch.OriginZ) * RayScratch.InvZ

	const Enter = math.max(0, math.min(T1X, T2X), math.min(T1Y, T2Y), math.min(T1Z, T2Z))
	const Exit = math.min(MaxDist, math.max(T1X, T2X), math.max(T1Y, T2Y), math.max(T1Z, T2Z))
	return if Enter <= Exit then Enter else math.huge
end

-- Functions --

--[=[
	Allocates an empty tree.
	@param Capacity number -- most items it will ever hold
	@return Tree
]=]
function Bvh.new(Capacity: number): Tree
	const Items = math.max(1, Capacity)
	return {
		Capacity = Items,
		ItemCount = 0,
		NodeCount = 0,
		-- a tree over N items never needs more than 2N - 1 nodes
		Nodes = buffer.create(Items * 2 * NODE_STRIDE),
		Bounds = buffer.create(Items * BOUNDS_STRIDE),
		Centroids = buffer.create(Items * CENTROID_STRIDE),
		Order = buffer.create(Items * 4),
		Ids = buffer.create(Items * 4),
		BuiltCost = 0,
		CurrentCost = 0,
	}
end

-- Throws away all items and nodes. The buffers stay allocated.
function Bvh.Clear(Tree: Tree)
	Tree.ItemCount = 0
	Tree.NodeCount = 0
	Tree.BuiltCost = 0
	Tree.CurrentCost = 0
end

--[=[
	Adds a box. Call Build afterwards, nothing is searchable until then.
	@param Id number -- what queries will give back for this box (an entity index, say)
	@return number -- the slot it was stored in, use it with SetItemBounds
]=]
function Bvh.AddItem(
	Tree: Tree,
	Id: number,
	MinX: number, MinY: number, MinZ: number,
	MaxX: number, MaxY: number, MaxZ: number
): number
	const Slot = Tree.ItemCount
	if Slot >= Tree.Capacity then
		error(`Bvh is full ({Tree.Capacity} items), make it bigger when you create it`)
	end
	Tree.ItemCount = Slot + 1
	buffer.writeu32(Tree.Ids, Slot * 4, Id)
	Bvh.SetItemBounds(Tree, Slot, MinX, MinY, MinZ, MaxX, MaxY, MaxZ)
	return Slot
end

-- Moves an existing box. Follow up with Refit once you've updated everything that moved.
function Bvh.SetItemBounds(
	Tree: Tree,
	Slot: number,
	MinX: number, MinY: number, MinZ: number,
	MaxX: number, MaxY: number, MaxZ: number
)
	const B = Slot * BOUNDS_STRIDE
	const Bounds = Tree.Bounds
	buffer.writef32(Bounds, B, MinX)
	buffer.writef32(Bounds, B + 4, MinY)
	buffer.writef32(Bounds, B + 8, MinZ)
	buffer.writef32(Bounds, B + BOUNDS_MAX, MaxX)
	buffer.writef32(Bounds, B + BOUNDS_MAX + 4, MaxY)
	buffer.writef32(Bounds, B + BOUNDS_MAX + 8, MaxZ)

	const C = Slot * CENTROID_STRIDE
	const Centroids = Tree.Centroids
	buffer.writef32(Centroids, C, (MinX + MaxX) * 0.5)
	buffer.writef32(Centroids, C + 4, (MinY + MaxY) * 0.5)
	buffer.writef32(Centroids, C + 8, (MinZ + MaxZ) * 0.5)
end

-- The id that was passed to AddItem for this slot.
function Bvh.GetItemId(Tree: Tree, Slot: number): number
	return buffer.readu32(Tree.Ids, Slot * 4)
end

--[=[
	Builds the whole tree from scratch using a binned surface area heuristic.
	Top-down, no recursion, nothing allocated.
]=]
function Bvh.Build(Tree: Tree)
	const Count = Tree.ItemCount
	if Count == 0 then
		Tree.NodeCount = 0
		Tree.BuiltCost = 0
		Tree.CurrentCost = 0
		return
	end

	const Nodes, Order, Bounds, Centroids = Tree.Nodes, Tree.Order, Tree.Bounds, Tree.Centroids
	for K = 0, Count - 1 do
		buffer.writeu32(Order, K * 4, K)
	end

	Tree.NodeCount = 1

	-- each stack frame is (node, start, end, depth)
	local Top = 1
	BuildStack[1], BuildStack[2], BuildStack[3], BuildStack[4] = 0, 0, Count, 0

	while Top > 0 do
		const Frame = (Top - 1) * 4
		const NodeIdx, Start, End, Depth = BuildStack[Frame + 1], BuildStack[Frame + 2], BuildStack[Frame + 3], BuildStack[Frame + 4]
		Top -= 1

		-- box around the items and around their centers, both in one pass
		local MinX, MinY, MinZ = math.huge, math.huge, math.huge
		local MaxX, MaxY, MaxZ = -math.huge, -math.huge, -math.huge
		local CMinX, CMinY, CMinZ = math.huge, math.huge, math.huge
		local CMaxX, CMaxY, CMaxZ = -math.huge, -math.huge, -math.huge
		for K = Start, End - 1 do
			const Slot = buffer.readu32(Order, K * 4)
			const B = Slot * BOUNDS_STRIDE
			const C = Slot * CENTROID_STRIDE
			MinX = math.min(MinX, buffer.readf32(Bounds, B))
			MinY = math.min(MinY, buffer.readf32(Bounds, B + 4))
			MinZ = math.min(MinZ, buffer.readf32(Bounds, B + 8))
			MaxX = math.max(MaxX, buffer.readf32(Bounds, B + BOUNDS_MAX))
			MaxY = math.max(MaxY, buffer.readf32(Bounds, B + BOUNDS_MAX + 4))
			MaxZ = math.max(MaxZ, buffer.readf32(Bounds, B + BOUNDS_MAX + 8))

			const CX, CY, CZ = buffer.readf32(Centroids, C), buffer.readf32(Centroids, C + 4), buffer.readf32(Centroids, C + 8)
			CMinX, CMaxX = math.min(CMinX, CX), math.max(CMaxX, CX)
			CMinY, CMaxY = math.min(CMinY, CY), math.max(CMaxY, CY)
			CMinZ, CMaxZ = math.min(CMinZ, CZ), math.max(CMaxZ, CZ)
		end

		const Off = NodeIdx * NODE_STRIDE
		buffer.writef32(Nodes, Off, MinX)
		buffer.writef32(Nodes, Off + 4, MinY)
		buffer.writef32(Nodes, Off + 8, MinZ)
		buffer.writef32(Nodes, Off + NODE_MAX, MaxX)
		buffer.writef32(Nodes, Off + NODE_MAX + 4, MaxY)
		buffer.writef32(Nodes, Off + NODE_MAX + 8, MaxZ)

		CentroidBounds[1], CentroidBounds[2], CentroidBounds[3] = CMinX, CMinY, CMinZ
		CentroidBounds[4], CentroidBounds[5], CentroidBounds[6] = CMaxX, CMaxY, CMaxZ

		const ItemsHere = End - Start
		local Mid, Axis = -1, 0
		if ItemsHere > 1 then
			Mid, Axis = chooseSplit(Tree, NodeIdx, Start, End, Depth)
		end

		if Mid < 0 then
			buffer.writeu32(Nodes, Off + NODE_FIRST, Start)
			buffer.writeu16(Nodes, Off + NODE_COUNT, ItemsHere)
			buffer.writeu16(Nodes, Off + NODE_AXIS, 0)
		else
			-- the two children always sit next to each other, so the node only stores the left one
			const Left = Tree.NodeCount
			Tree.NodeCount = Left + 2
			buffer.writeu32(Nodes, Off + NODE_FIRST, Left)
			buffer.writeu16(Nodes, Off + NODE_COUNT, 0)
			buffer.writeu16(Nodes, Off + NODE_AXIS, Axis)

			const Next = Top * 4
			BuildStack[Next + 1], BuildStack[Next + 2], BuildStack[Next + 3], BuildStack[Next + 4] = Left + 1, Mid, End, Depth + 1
			BuildStack[Next + 5], BuildStack[Next + 6], BuildStack[Next + 7], BuildStack[Next + 8] = Left, Start, Mid, Depth + 1
			Top += 2
		end
	end

	Tree.BuiltCost = measureCost(Tree)
	Tree.CurrentCost = Tree.BuiltCost
end

--[=[
	Recomputes every node's box from the item bounds without changing the tree's shape. Much
	cheaper than Build, but the more things move the worse the boxes overlap.
	Works because children are always allocated after their parent, so going backwards through
	the node array always finishes the children first.
]=]
function Bvh.Refit(Tree: Tree)
	const Nodes, Order, Bounds = Tree.Nodes, Tree.Order, Tree.Bounds

	for NodeIdx = Tree.NodeCount - 1, 0, -1 do
		const Off = NodeIdx * NODE_STRIDE
		const Count = buffer.readu16(Nodes, Off + NODE_COUNT)
		local MinX, MinY, MinZ = math.huge, math.huge, math.huge
		local MaxX, MaxY, MaxZ = -math.huge, -math.huge, -math.huge

		if Count > 0 then
			const First = buffer.readu32(Nodes, Off + NODE_FIRST)
			for K = First, First + Count - 1 do
				const B = buffer.readu32(Order, K * 4) * BOUNDS_STRIDE
				MinX = math.min(MinX, buffer.readf32(Bounds, B))
				MinY = math.min(MinY, buffer.readf32(Bounds, B + 4))
				MinZ = math.min(MinZ, buffer.readf32(Bounds, B + 8))
				MaxX = math.max(MaxX, buffer.readf32(Bounds, B + BOUNDS_MAX))
				MaxY = math.max(MaxY, buffer.readf32(Bounds, B + BOUNDS_MAX + 4))
				MaxZ = math.max(MaxZ, buffer.readf32(Bounds, B + BOUNDS_MAX + 8))
			end
		else
			const L = buffer.readu32(Nodes, Off + NODE_FIRST) * NODE_STRIDE
			const R = L + NODE_STRIDE
			MinX = math.min(buffer.readf32(Nodes, L), buffer.readf32(Nodes, R))
			MinY = math.min(buffer.readf32(Nodes, L + 4), buffer.readf32(Nodes, R + 4))
			MinZ = math.min(buffer.readf32(Nodes, L + 8), buffer.readf32(Nodes, R + 8))
			MaxX = math.max(buffer.readf32(Nodes, L + NODE_MAX), buffer.readf32(Nodes, R + NODE_MAX))
			MaxY = math.max(buffer.readf32(Nodes, L + NODE_MAX + 4), buffer.readf32(Nodes, R + NODE_MAX + 4))
			MaxZ = math.max(buffer.readf32(Nodes, L + NODE_MAX + 8), buffer.readf32(Nodes, R + NODE_MAX + 8))
		end

		buffer.writef32(Nodes, Off, MinX)
		buffer.writef32(Nodes, Off + 4, MinY)
		buffer.writef32(Nodes, Off + 8, MinZ)
		buffer.writef32(Nodes, Off + NODE_MAX, MaxX)
		buffer.writef32(Nodes, Off + NODE_MAX + 4, MaxY)
		buffer.writef32(Nodes, Off + NODE_MAX + 8, MaxZ)
	end

	Tree.CurrentCost = measureCost(Tree)
end

-- True once refitting has made the tree noticeably worse than it was right after a build.
function Bvh.ShouldRebuild(Tree: Tree): boolean
	return Tree.BuiltCost > 0 and Tree.CurrentCost > Tree.BuiltCost * REBUILD_RATIO
end

--[=[
	Writes the id of every item that might be inside the camera's view into `Out` (u32 each) and
	returns how many it wrote. Uses the same near/far/guard band test as RenderEntityStageHelper,
	so anything it drops would have been dropped there too.

	The ids come out roughly front to back (nearer subtrees first), which the tile rasterizer's
	Hi-Z likes. If `Out` fills up it just stops, so size it for Tree.Capacity.
	@param Cam Frustum -- a CameraFrame works
	@param Out buffer -- 4 bytes per id
	@param MaxOut number -- how many ids fit in Out
	@return number
]=]
function Bvh.QueryFrustum(Tree: Tree, Cam: Frustum, Out: buffer, MaxOut: number): number
	if Tree.NodeCount == 0 then
		return 0
	end

	const Nodes, Order, Ids = Tree.Nodes, Tree.Order, Tree.Ids

	-- pull the camera apart into plain numbers once, vector fields are slower to hit in a loop
	const PosX, PosY, PosZ = Cam.Pos.x, Cam.Pos.y, Cam.Pos.z
	const RightX, RightY, RightZ = Cam.Right.x, Cam.Right.y, Cam.Right.z
	const UpX, UpY, UpZ = Cam.Up.x, Cam.Up.y, Cam.Up.z
	const LookX, LookY, LookZ = Cam.Look.x, Cam.Look.y, Cam.Look.z
	const ARightX, ARightY, ARightZ = math.abs(RightX), math.abs(RightY), math.abs(RightZ)
	const AUpX, AUpY, AUpZ = math.abs(UpX), math.abs(UpY), math.abs(UpZ)
	const ALookX, ALookY, ALookZ = math.abs(LookX), math.abs(LookY), math.abs(LookZ)
	const GuardX, GuardY = Cam.GuardBandX, Cam.GuardBandY

	local Found = 0
	-- stack entries are node * 2 + (1 if we already know the whole subtree is inside the view)
	local Top = 1
	TraversalStack[1] = 0

	while Top > 0 do
		const Entry = TraversalStack[Top]
		Top -= 1
		const NodeIdx = Entry // 2
		const KnownInside = Entry % 2 == 1
		const Off = NodeIdx * NODE_STRIDE

		local Inside = KnownInside
		if not KnownInside then
			const MinX, MinY, MinZ = buffer.readf32(Nodes, Off), buffer.readf32(Nodes, Off + 4), buffer.readf32(Nodes, Off + 8)
			const MaxX, MaxY, MaxZ = buffer.readf32(Nodes, Off + NODE_MAX), buffer.readf32(Nodes, Off + NODE_MAX + 4), buffer.readf32(Nodes, Off + NODE_MAX + 8)
			const ExtX, ExtY, ExtZ = (MaxX - MinX) * 0.5, (MaxY - MinY) * 0.5, (MaxZ - MinZ) * 0.5
			const RelX, RelY, RelZ = (MinX + MaxX) * 0.5 - PosX, (MinY + MaxY) * 0.5 - PosY, (MinZ + MaxZ) * 0.5 - PosZ

			-- depth: is the box entirely in front of the near plane / behind the far plane?
			const CenterZ = RelX * LookX + RelY * LookY + RelZ * LookZ
			const DepthExt = ALookX * ExtX + ALookY * ExtY + ALookZ * ExtZ
			const ZMax, ZMin = CenterZ + DepthExt, CenterZ - DepthExt
			if ZMax < NEAR_CLIP or ZMin > FAR_CLIP then
				continue
			end

			-- sides: the guard band gets wider with distance, so test against the box's farthest point
			const CenterX = RelX * RightX + RelY * RightY + RelZ * RightZ
			const SideExtX = ARightX * ExtX + ARightY * ExtY + ARightZ * ExtZ
			const HalfWidth = math.max(ZMax, NEAR_CLIP) * GuardX
			if CenterX + SideExtX < -HalfWidth or CenterX - SideExtX > HalfWidth then
				continue
			end

			const CenterY = RelX * UpX + RelY * UpY + RelZ * UpZ
			const SideExtY = AUpX * ExtX + AUpY * ExtY + AUpZ * ExtZ
			const HalfHeight = math.max(ZMax, NEAR_CLIP) * GuardY
			if CenterY + SideExtY < -HalfHeight or CenterY - SideExtY > HalfHeight then
				continue
			end

			-- if even the nearest face is comfortably inside every plane, the children don't need testing
			Inside = ZMin >= NEAR_CLIP and ZMax <= FAR_CLIP
				and math.abs(CenterX) + SideExtX <= ZMin * GuardX
				and math.abs(CenterY) + SideExtY <= ZMin * GuardY
		end

		const Count = buffer.readu16(Nodes, Off + NODE_COUNT)
		if Count > 0 then
			const First = buffer.readu32(Nodes, Off + NODE_FIRST)
			for K = First, First + Count - 1 do
				if Found >= MaxOut then
					return Found
				end
				buffer.writeu32(Out, Found * 4, buffer.readu32(Ids, buffer.readu32(Order, K * 4) * 4))
				Found += 1
			end
		else
			const Left = buffer.readu32(Nodes, Off + NODE_FIRST)
			const Axis = buffer.readu16(Nodes, Off + NODE_AXIS)
			const LookAlongAxis = if Axis == 0 then LookX elseif Axis == 1 then LookY else LookZ

			-- the left child has the lower coordinates. if we're looking toward +axis those are
			-- the closer ones, otherwise it's the right child.
			const Near, Far = if LookAlongAxis >= 0 then Left else Left + 1, if LookAlongAxis >= 0 then Left + 1 else Left
			const Flag = if Inside then 1 else 0
			TraversalStack[Top + 1] = Far * 2 + Flag
			TraversalStack[Top + 2] = Near * 2 + Flag
			Top += 2
		end
	end

	return Found
end

--[=[
	Writes the id of every item whose box overlaps the given box. Checks each item's own box in
	the leaves, so what you get back really does overlap.
	@return number -- how many ids were written
]=]
function Bvh.QueryAabb(
	Tree: Tree,
	MinX: number, MinY: number, MinZ: number,
	MaxX: number, MaxY: number, MaxZ: number,
	Out: buffer,
	MaxOut: number
): number
	if Tree.NodeCount == 0 then
		return 0
	end

	const Nodes, Order, Ids, Bounds = Tree.Nodes, Tree.Order, Tree.Ids, Tree.Bounds
	local Found = 0
	local Top = 1
	TraversalStack[1] = 0

	while Top > 0 do
		const NodeIdx = TraversalStack[Top]
		Top -= 1
		const Off = NodeIdx * NODE_STRIDE

		if
			buffer.readf32(Nodes, Off) > MaxX or buffer.readf32(Nodes, Off + NODE_MAX) < MinX
			or buffer.readf32(Nodes, Off + 4) > MaxY or buffer.readf32(Nodes, Off + NODE_MAX + 4) < MinY
			or buffer.readf32(Nodes, Off + 8) > MaxZ or buffer.readf32(Nodes, Off + NODE_MAX + 8) < MinZ
		then
			continue
		end

		const Count = buffer.readu16(Nodes, Off + NODE_COUNT)
		if Count > 0 then
			const First = buffer.readu32(Nodes, Off + NODE_FIRST)
			for K = First, First + Count - 1 do
				const Slot = buffer.readu32(Order, K * 4)
				const B = Slot * BOUNDS_STRIDE
				if
					buffer.readf32(Bounds, B) <= MaxX and buffer.readf32(Bounds, B + BOUNDS_MAX) >= MinX
					and buffer.readf32(Bounds, B + 4) <= MaxY and buffer.readf32(Bounds, B + BOUNDS_MAX + 4) >= MinY
					and buffer.readf32(Bounds, B + 8) <= MaxZ and buffer.readf32(Bounds, B + BOUNDS_MAX + 8) >= MinZ
				then
					if Found >= MaxOut then
						return Found
					end
					buffer.writeu32(Out, Found * 4, buffer.readu32(Ids, Slot * 4))
					Found += 1
				end
			end
		else
			const Left = buffer.readu32(Nodes, Off + NODE_FIRST)
			TraversalStack[Top + 1] = Left
			TraversalStack[Top + 2] = Left + 1
			Top += 2
		end
	end

	return Found
end

--[=[
	Walks the tree nearest-first and calls `Visit` for every item box the ray passes through.
	The tree only knows about boxes, so the visitor is where you do the real test against the
	actual shape. Return the hit distance from it and the ray gets shorter, which lets the rest
	of the tree skip everything that's farther away.
	@param RayIn Ray -- origin and direction (direction doesn't need to be normalized, but then distances are in units of it)
	@param MaxDist number -- how far to look
	@param Visit RayVisitor
	@return number? -- the closest distance a visitor returned, or nil if nothing was hit
]=]
function Bvh.Raycast(Tree: Tree, RayIn: Ray, MaxDist: number, Visit: RayVisitor): number?
	if Tree.NodeCount == 0 then
		return nil
	end

	RayScratch.OriginX, RayScratch.OriginY, RayScratch.OriginZ = RayIn.Origin.x, RayIn.Origin.y, RayIn.Origin.z
	RayScratch.InvX = safeInverse(RayIn.Direction.x)
	RayScratch.InvY = safeInverse(RayIn.Direction.y)
	RayScratch.InvZ = safeInverse(RayIn.Direction.z)

	const Nodes, Order, Ids, Bounds = Tree.Nodes, Tree.Order, Tree.Ids, Tree.Bounds
	local Best = MaxDist
	local Hit = false

	const RootEnter = boxEnterDistance(Nodes, 0, NODE_MAX, Best)
	if RootEnter == math.huge then
		return nil
	end

	local Top = 1
	TraversalStack[1], TraversalDist[1] = 0, RootEnter

	while Top > 0 do
		const NodeIdx, Enter = TraversalStack[Top], TraversalDist[Top]
		Top -= 1

		-- Best may have shrunk since this was pushed
		if Enter > Best then
			continue
		end

		const Off = NodeIdx * NODE_STRIDE
		const Count = buffer.readu16(Nodes, Off + NODE_COUNT)
		if Count > 0 then
			const First = buffer.readu32(Nodes, Off + NODE_FIRST)
			for K = First, First + Count - 1 do
				const Slot = buffer.readu32(Order, K * 4)
				const B = Slot * BOUNDS_STRIDE
				const ItemEnter = boxEnterDistance(Bounds, B, B + BOUNDS_MAX, Best)
				if ItemEnter < math.huge then
					const Result = Visit(buffer.readu32(Ids, Slot * 4), ItemEnter)
					if Result ~= nil and Result <= Best then
						Best, Hit = Result, true
					end
				end
			end
		else
			const Left = buffer.readu32(Nodes, Off + NODE_FIRST)
			const LeftOff = Left * NODE_STRIDE
			const RightOff = LeftOff + NODE_STRIDE
			const LeftEnter = boxEnterDistance(Nodes, LeftOff, LeftOff + NODE_MAX, Best)
			const RightEnter = boxEnterDistance(Nodes, RightOff, RightOff + NODE_MAX, Best)

			const NearIdx, NearEnter = if LeftEnter <= RightEnter then Left else Left + 1, if LeftEnter <= RightEnter then LeftEnter else RightEnter
			const FarIdx, FarEnter = if LeftEnter <= RightEnter then Left + 1 else Left, if LeftEnter <= RightEnter then RightEnter else LeftEnter

			-- far goes on first so the near child is the one that gets popped
			if FarEnter < math.huge then
				Top += 1
				TraversalStack[Top], TraversalDist[Top] = FarIdx, FarEnter
			end
			if NearEnter < math.huge then
				Top += 1
				TraversalStack[Top], TraversalDist[Top] = NearIdx, NearEnter
			end
		end
	end

	return if Hit then Best else nil
end

return Bvh
