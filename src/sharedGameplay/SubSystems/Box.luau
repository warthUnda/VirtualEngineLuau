--!strict
--!native
--!optimize 2

--[=[
	@class BoxFacade
	Gameplay-facing facade over `Shared.SubSystems.Box` providing axis-aligned,
	CFrame-oriented, and radius spatial queries against `HashGrid`, plus boolean
	overlap helpers and safe snapshot copying of reused read-only result views.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const SystemsFolder = SharedFolder:WaitForChild("Systems")
const SubSystemsFolder = SharedFolder:WaitForChild("SubSystems")

-- Libraries --
const HashGridSystem = require(SystemsFolder:WaitForChild("HashGrid"))
const BoxSystem = require(SubSystemsFolder:WaitForChild("Box"))

-- Configs --
const AXIS_RIGHT = Vector3.xAxis
const AXIS_UP = Vector3.yAxis
const AXIS_LOOK = Vector3.zAxis

export type HashGrid = HashGridSystem.HashGrid

-- Tables --
local Box = {}

-- Functions --

-- ============================================================================
-- 1. SPATIAL BOX & RADIUS QUERIES
-- ============================================================================

--[=[
	Queries `Grid` for unique ECS `EntityId`s overlapping an oriented box specified by basis vectors.
	Returns a zero-allocation frozen read-only view reused across subsequent `QueryBox` calls.

	@param Position Vector3 -- World-space box center.
	@param RightVector Vector3 -- Unit right basis axis.
	@param UpVector Vector3 -- Unit up basis axis.
	@param LookVector Vector3 -- Unit look basis axis.
	@param Size Vector3 -- Full box dimensions.
	@param Grid HashGrid -- Active spatial HashGrid instance.
	@return { number } -- Frozen read-only view of overlapping ECS `EntityId`s.
]=]
function Box.QueryBox(
	Position: Vector3,
	RightVector: Vector3,
	UpVector: Vector3,
	LookVector: Vector3,
	Size: Vector3,
	Grid: HashGrid
): { number }
	return BoxSystem.GetPartsInBox(Position, RightVector, UpVector, LookVector, Size, Grid)
end

--[=[
	Queries `Grid` for unique ECS `EntityId`s overlapping an oriented box defined by `BoxCFrame` and `Size`.

	@param BoxCFrame CFrame -- World-space center and orientation.
	@param Size Vector3 -- Full box dimensions.
	@param Grid HashGrid -- Active spatial HashGrid instance.
	@return { number } -- Frozen read-only view of overlapping ECS `EntityId`s.
]=]
function Box.QueryBoxFromCFrame(BoxCFrame: CFrame, Size: Vector3, Grid: HashGrid): { number }
	return BoxSystem.GetPartsInBox(
		BoxCFrame.Position,
		BoxCFrame.RightVector,
		BoxCFrame.UpVector,
		BoxCFrame.LookVector,
		Size,
		Grid
	)
end

--[=[
	Queries `Grid` for unique ECS `EntityId`s overlapping an axis-aligned box at `Center`.

	@param Center Vector3 -- World-space box center.
	@param Size Vector3 -- Full box dimensions.
	@param Grid HashGrid -- Active spatial HashGrid instance.
	@return { number } -- Frozen read-only view of overlapping ECS `EntityId`s.
]=]
function Box.QueryAxisAlignedBox(Center: Vector3, Size: Vector3, Grid: HashGrid): { number }
	return BoxSystem.GetPartsInBox(Center, AXIS_RIGHT, AXIS_UP, AXIS_LOOK, Size, Grid)
end

--[=[
	Queries `Grid` for unique ECS `EntityId`s within `Range` studs of `Position`.
	Returns a zero-allocation frozen read-only view reused across subsequent `QueryRadius` calls.

	@param Position Vector3 -- World-space query center.
	@param Range number -- Search radius in studs.
	@param Grid HashGrid -- Active spatial HashGrid instance.
	@return { number } -- Frozen read-only view of nearby ECS `EntityId`s.
]=]
function Box.QueryRadius(Position: Vector3, Range: number, Grid: HashGrid): { number }
	return BoxSystem.GetPartsInBounds(Position, Range, Grid)
end

-- ============================================================================
-- 2. BOOLEAN OVERLAP & SNAPSHOT HELPERS
-- ============================================================================

--[=[
	Returns `true` when at least one ECS entity overlaps the sphere `(Position, Range)`.

	@param Position Vector3 -- World-space query center.
	@param Range number -- Search radius in studs.
	@param Grid HashGrid -- Active spatial HashGrid instance.
	@return boolean -- True if any entity overlaps the radius.
]=]
function Box.HasPartsInRadius(Position: Vector3, Range: number, Grid: HashGrid): boolean
	return #BoxSystem.GetPartsInBounds(Position, Range, Grid) > 0
end

--[=[
	Returns `true` when at least one ECS entity overlaps the target box (oriented if `BoxCFrame` is given).

	@param Center Vector3 -- World-space box center.
	@param Size Vector3 -- Full box dimensions.
	@param Grid HashGrid -- Active spatial HashGrid instance.
	@param BoxCFrame CFrame? -- Optional oriented transform (position ignored if `Center` differs; uses `BoxCFrame` axes).
	@return boolean -- True if any entity overlaps the box.
]=]
function Box.HasPartsInBox(Center: Vector3, Size: Vector3, Grid: HashGrid, BoxCFrame: CFrame?): boolean
	if BoxCFrame ~= nil then
		return #BoxSystem.GetPartsInBox(
			Center,
			BoxCFrame.RightVector,
			BoxCFrame.UpVector,
			BoxCFrame.LookVector,
			Size,
			Grid
		) > 0
	end
	return #BoxSystem.GetPartsInBox(Center, AXIS_RIGHT, AXIS_UP, AXIS_LOOK, Size, Grid) > 0
end

--[=[
	Copies IDs out of a read-only `Box` query view into a caller-owned array so results
	survive subsequent `QueryBox` or `QueryRadius` calls.

	@param Results { number } -- Read-only view returned by a `Box` query.
	@param OutIds { number }? -- Optional pre-allocated destination array (cleared before writing).
	@return { number } -- Mutable array containing copied `EntityId`s.
]=]
function Box.CopyIds(Results: { number }, OutIds: { number }?): { number }
	const Count = #Results :: number
	const Dest = if OutIds ~= nil then OutIds else table.create(Count) :: { number }
	if OutIds ~= nil then
		table.clear(Dest)
	end
	for Index = 1, Count do
		Dest[Index] = Results[Index]
	end
	return Dest
end

return Box
