--!strict
--!native
--!optimize 2

-- Imports --
const RenderConfig = require(script.Parent.Parent.Parent.Parent:WaitForChild("Configs"):WaitForChild("RenderConfig"))
const BvhBuildHelper = require(script.Parent:WaitForChild("BvhBuildHelper"))
const BvhQueryHelper = require(script.Parent:WaitForChild("BvhQueryHelper"))

-- Settings --
const Config = RenderConfig :: any
const REBUILD_RATIO = (Config.BvhRebuildRatio or 1.5) :: number
const NODE_STRIDE = 32 :: number
const NODE_FIRST = 12 :: number
const NODE_MAX = 16 :: number
const NODE_COUNT = 28 :: number
const BOUNDS_STRIDE = 24 :: number
const BOUNDS_MAX = 12 :: number
const CENTROID_STRIDE = 12 :: number

export type Tree = BvhBuildHelper.TreeData
export type Frustum = BvhQueryHelper.Frustum
export type Ray = BvhQueryHelper.Ray
export type RayVisitor = BvhQueryHelper.RayVisitor

-- Variables --
local Bvh = {
	QueryFrustum = BvhQueryHelper.QueryFrustum,
	Raycast = BvhQueryHelper.Raycast,
}

-- Functions --

--[=[
	Allocates a flat-buffer BVH with capacity for `Capacity` items.
]=]
function Bvh.new(Capacity: number): Tree
	const Items = math.max(1, Capacity) :: number
	return {
		Capacity = Items, ItemCount = 0, NodeCount = 0,
		Nodes = buffer.create(Items * 2 * NODE_STRIDE),
		Bounds = buffer.create(Items * BOUNDS_STRIDE),
		Centroids = buffer.create(Items * CENTROID_STRIDE),
		Order = buffer.create(Items * 4),
		Ids = buffer.create(Items * 4),
		BuiltCost = 0, CurrentCost = 0,
	}
end

--[=[
	Resets item and node counts without reallocating buffers.
]=]
function Bvh.Clear(Tree: Tree)
	Tree.ItemCount, Tree.NodeCount, Tree.BuiltCost, Tree.CurrentCost = 0, 0, 0, 0
end

--[=[
	Appends an AABB item to `Tree` prior to `Bvh.Build`.
]=]
function Bvh.AddItem(
	Tree: Tree, Id: number, MinX: number, MinY: number, MinZ: number, MaxX: number, MaxY: number, MaxZ: number
): number
	const Slot = Tree.ItemCount :: number
	if Slot >= Tree.Capacity then
		error(`Bvh is full ({Tree.Capacity} items), make it bigger when you create it`)
	end
	Tree.ItemCount = Slot + 1
	buffer.writeu32(Tree.Ids, Slot * 4, Id)
	Bvh.SetItemBounds(Tree, Slot, MinX, MinY, MinZ, MaxX, MaxY, MaxZ)
	return Slot
end

--[=[
	Updates the world AABB and centroid of leaf-ordered `Slot`.
]=]
function Bvh.SetItemBounds(
	Tree: Tree, Slot: number, MinX: number, MinY: number, MinZ: number, MaxX: number, MaxY: number, MaxZ: number
)
	const B, Bounds = Slot * BOUNDS_STRIDE, Tree.Bounds
	buffer.writef32(Bounds, B, MinX); buffer.writef32(Bounds, B + 4, MinY); buffer.writef32(Bounds, B + 8, MinZ)
	buffer.writef32(Bounds, B + BOUNDS_MAX, MaxX); buffer.writef32(Bounds, B + BOUNDS_MAX + 4, MaxY); buffer.writef32(Bounds, B + BOUNDS_MAX + 8, MaxZ)

	const C, Centroids = Slot * CENTROID_STRIDE, Tree.Centroids
	buffer.writef32(Centroids, C, (MinX + MaxX) * 0.5)
	buffer.writef32(Centroids, C + 4, (MinY + MaxY) * 0.5)
	buffer.writef32(Centroids, C + 8, (MinZ + MaxZ) * 0.5)
end

--[=[
	Returns the payload ID stored at `Slot`.
]=]
function Bvh.GetItemId(Tree: Tree, Slot: number): number
	return buffer.readu32(Tree.Ids, Slot * 4)
end

--[=[
	Builds the binned SAH hierarchy and permutes item buffers into leaf order.
]=]
function Bvh.Build(Tree: Tree)
	BvhBuildHelper.Build(Tree)
end

--[=[
	Refits node AABBs bottom-up over contiguous leaf-ordered item bounds.
]=]
function Bvh.Refit(Tree: Tree, SkipCostMeasure: boolean?)
	const Nodes, Bounds = Tree.Nodes, Tree.Bounds
	for NodeIdx = Tree.NodeCount - 1, 0, -1 do
		const Off = NodeIdx * NODE_STRIDE :: number
		const Count = buffer.readu16(Nodes, Off + NODE_COUNT) :: number
		local MinX, MinY, MinZ = math.huge, math.huge, math.huge
		local MaxX, MaxY, MaxZ = -math.huge, -math.huge, -math.huge

		if Count > 0 then
			const First = buffer.readu32(Nodes, Off + NODE_FIRST) :: number
			for K = First, First + Count - 1 do
				const B = K * BOUNDS_STRIDE :: number
				MinX, MinY, MinZ = math.min(MinX, buffer.readf32(Bounds, B)), math.min(MinY, buffer.readf32(Bounds, B + 4)), math.min(MinZ, buffer.readf32(Bounds, B + 8))
				MaxX, MaxY, MaxZ = math.max(MaxX, buffer.readf32(Bounds, B + BOUNDS_MAX)), math.max(MaxY, buffer.readf32(Bounds, B + BOUNDS_MAX + 4)), math.max(MaxZ, buffer.readf32(Bounds, B + BOUNDS_MAX + 8))
			end
		else
			const L = buffer.readu32(Nodes, Off + NODE_FIRST) * NODE_STRIDE :: number
			const R = L + NODE_STRIDE :: number
			MinX, MinY, MinZ = math.min(buffer.readf32(Nodes, L), buffer.readf32(Nodes, R)), math.min(buffer.readf32(Nodes, L + 4), buffer.readf32(Nodes, R + 4)), math.min(buffer.readf32(Nodes, L + 8), buffer.readf32(Nodes, R + 8))
			MaxX, MaxY, MaxZ = math.max(buffer.readf32(Nodes, L + NODE_MAX), buffer.readf32(Nodes, R + NODE_MAX)), math.max(buffer.readf32(Nodes, L + NODE_MAX + 4), buffer.readf32(Nodes, R + NODE_MAX + 4)), math.max(buffer.readf32(Nodes, L + NODE_MAX + 8), buffer.readf32(Nodes, R + NODE_MAX + 8))
		end

		buffer.writef32(Nodes, Off, MinX); buffer.writef32(Nodes, Off + 4, MinY); buffer.writef32(Nodes, Off + 8, MinZ)
		buffer.writef32(Nodes, Off + NODE_MAX, MaxX); buffer.writef32(Nodes, Off + NODE_MAX + 4, MaxY); buffer.writef32(Nodes, Off + NODE_MAX + 8, MaxZ)
	end

	if not SkipCostMeasure then
		Tree.CurrentCost = BvhBuildHelper.MeasureCost(Tree)
	end
end

--[=[
	Returns whether SAH quality has degraded enough to warrant `Bvh.Build`.
]=]
function Bvh.ShouldRebuild(Tree: Tree): boolean
	return Tree.BuiltCost > 0 and Tree.CurrentCost > Tree.BuiltCost * REBUILD_RATIO
end

return Bvh
