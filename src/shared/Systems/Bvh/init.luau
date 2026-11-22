--!strict
--[[
	Simple BVH (Bounding Volume Hierarchy) for raycasting against triangles.

	Pieces:
	  1. Triangle   : three points (plus a centroid used for splitting)
	  2. Node       : a box (min/max corners) + either two children or a few triangles
	  3. build()    : recursively splits triangles into two groups, boxes each group
	  4. raycast()  : walks the tree, skipping boxes the ray misses

	Ray formula:  point = origin + direction * t
]]

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local BvhConfigs = require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Configs"):WaitForChild("BvhConfigs"))

local BVH = {}

export type Triangle = {
	a: Vector3,
	b: Vector3,
	c: Vector3,
	centroid: Vector3,
}

export type Node = {
	min: Vector3,
	max: Vector3,
	left: Node?,
	right: Node?,
	tris: { Triangle }?, -- only set on leaf nodes
}

export type Hit = {
	t: number,
	position: Vector3,
	normal: Vector3,
	triangle: Triangle,
}

local MAX_TRIS_PER_LEAF = BvhConfigs.MaxTrisPerLeaf
local EPSILON = BvhConfigs.Epsilon
local DEFAULT_MAX_DISTANCE = BvhConfigs.DefaultMaxDistance

----------------------------------------------------------------------
-- Triangles
----------------------------------------------------------------------

function BVH.NewTriangle(A: Vector3, B: Vector3, C: Vector3): Triangle
	return { a = A, b = B, c = C, centroid = (A + B + C) * 0.33 }
end

----------------------------------------------------------------------
-- Building
----------------------------------------------------------------------

-- Smallest box that contains every triangle in the list
local function BoundsOf(Tris: { Triangle }): (Vector3, Vector3)
	local Mn = Vector3.new(math.huge, math.huge, math.huge)
	local Mx = Vector3.new(-math.huge, -math.huge, -math.huge)
	for _, Tri in Tris do
		Mn = Mn:Min(Tri.a):Min(Tri.b):Min(Tri.c)
		Mx = Mx:Max(Tri.a):Max(Tri.b):Max(Tri.c)
	end
	return Mn, Mx
end

local function AxisValue(V: Vector3, Axis: string): number
	return (V :: any)[Axis]
end

local function Build(Tris: { Triangle }): Node
	local Mn, Mx = BoundsOf(Tris)

	-- Few triangles left: stop splitting, make a leaf
	if #Tris <= MAX_TRIS_PER_LEAF then
		return { min = Mn, max = Mx, tris = Tris }
	end

	-- Pick the longest side of the box to split along
	local Size = Mx - Mn
	local Axis = "X"
	if Size.Y > Size.X and Size.Y >= Size.Z then
		Axis = "Y"
	elseif Size.Z > Size.X and Size.Z > Size.Y then
		Axis = "Z"
	end

	-- Sort by centroid along that axis, then cut the list in half
	table.sort(Tris, function(P, Q)
		return AxisValue(P.centroid, Axis) < AxisValue(Q.centroid, Axis)
	end)

	local Mid = #Tris // 2
	local LeftTris = table.move(Tris, 1, Mid, 1, {})
	local RightTris = table.move(Tris, Mid + 1, #Tris, 1, {})

	return {
		min = Mn,
		max = Mx,
		left = Build(LeftTris),
		right = Build(RightTris),
	}
end

function BVH.Build(Tris: { Triangle }): Node
	assert(#Tris > 0, "BVH.build needs at least one triangle")
	return Build(table.clone(Tris)) -- clone so the caller's list isn't reordered
end

----------------------------------------------------------------------
-- Intersection tests
----------------------------------------------------------------------

-- Ray vs box (slab method). Returns the entry distance, or nil on a miss.
-- invDir = 1 / direction (computed once per ray, reused for every box).
local function rayBox(origin: Vector3, invDir: Vector3, mn: Vector3, mx: Vector3): number?
	local t1 = (mn.X - origin.X) * invDir.X
	local t2 = (mx.X - origin.X) * invDir.X
	local tmin = math.min(t1, t2)
	local tmax = math.max(t1, t2)

	t1 = (mn.Y - origin.Y) * invDir.Y
	t2 = (mx.Y - origin.Y) * invDir.Y
	tmin = math.max(tmin, math.min(t1, t2))
	tmax = math.min(tmax, math.max(t1, t2))

	t1 = (mn.Z - origin.Z) * invDir.Z
	t2 = (mx.Z - origin.Z) * invDir.Z
	tmin = math.max(tmin, math.min(t1, t2))
	tmax = math.min(tmax, math.max(t1, t2))

	if tmax >= math.max(tmin, 0) then
		return math.max(tmin, 0)
	end
	return nil
end

-- Ray vs triangle (Moller-Trumbore). Returns distance t, or nil on a miss.
local function rayTriangle(origin: Vector3, dir: Vector3, tri: Triangle): number?
	local edge1 = tri.b - tri.a
	local edge2 = tri.c - tri.a

	local p = dir:Cross(edge2)
	local det = edge1:Dot(p)
	if math.abs(det) < EPSILON then
		return nil -- ray is parallel to the triangle
	end

	local invDet = 1 / det
	local s = origin - tri.a

	local u = s:Dot(p) * invDet
	if u < 0 or u > 1 then
		return nil
	end

	local q = s:Cross(edge1)
	local v = dir:Dot(q) * invDet
	if v < 0 or u + v > 1 then
		return nil
	end

	local t = edge2:Dot(q) * invDet
	if t > EPSILON then
		return t
	end
	return nil
end

----------------------------------------------------------------------
-- Traversal
----------------------------------------------------------------------

type Best = { t: number, triangle: Triangle? }

local function traverse(node: Node, origin: Vector3, dir: Vector3, invDir: Vector3, best: Best)
	-- Leaf: do the real (expensive) triangle tests
	if node.tris then
		for _, tri in node.tris do
			local t = rayTriangle(origin, dir, tri)
			if t and t < best.t then
				best.t = t
				best.triangle = tri
			end
		end
		return
	end

	-- Inner node: test both child boxes
	local left = node.left :: Node
	local right = node.right :: Node
	local tLeft = rayBox(origin, invDir, left.min, left.max)
	local tRight = rayBox(origin, invDir, right.min, right.max)

	-- Visit the nearer box first, so we find a close hit early
	-- and can skip more of the farther one
	local nearNode, farNode, nearT, farT = left, right, tLeft, tRight
	if tLeft == nil or (tRight ~= nil and tRight < tLeft) then
		nearNode, farNode, nearT, farT = right, left, tRight, tLeft
	end

	if nearT and nearT < best.t then
		traverse(nearNode, origin, dir, invDir, best)
	end
	-- Re-check best.t: the near side may have found a hit closer than the far box
	if farT and farT < best.t then
		traverse(farNode, origin, dir, invDir, best)
	end
end

local function safeInverse(value: number): number
	if math.abs(value) < 1e-12 then
		return if value < 0 then -1e12 else 1e12
	end
	return 1 / value
end

function BVH.raycast(root: Node, origin: Vector3, direction: Vector3, maxDistance: number?): (Hit?, number?)
	local dir = direction.Unit -- normalized, so t is a real distance
	local invDir = Vector3.new(safeInverse(dir.X), safeInverse(dir.Y), safeInverse(dir.Z))

	local best: Best = { t = maxDistance or DEFAULT_MAX_DISTANCE, triangle = nil }
	traverse(root, origin, dir, invDir, best)

	local tri = best.triangle
	if not tri then
		return nil, nil
	end

	local normal = (tri.b - tri.a):Cross(tri.c - tri.a).Unit
	return {
		t = best.t,
		position = origin + dir * best.t,
		normal = normal,
		triangle = tri,
	},
		best.t
end

return BVH

--[[
	USAGE EXAMPLE

	local BVH = require(path.to.BVH)

	local tris = {
		BVH.newTriangle(Vector3.new(0, 0, 0), Vector3.new(10, 0, 0), Vector3.new(0, 0, 10)),
		-- ...add as many as you like
	}

	local root = BVH.build(tris) -- build once

	local hit = BVH.raycast(root, Vector3.new(2, 5, 2), Vector3.new(0, -1, 0), 100)
	if hit then
		print("Hit at", hit.position, "distance", hit.t)
	end
]]
