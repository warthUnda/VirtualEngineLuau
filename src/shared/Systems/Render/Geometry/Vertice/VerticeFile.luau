--!strict
--!native
--!optimize 2

--[=[
	Canonical shape mesh registry mapping ShapeId <-> ShapeName and prebuilt ShapeMesh descriptors.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Libraries --
const RenderConfig =
	require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Configs"):WaitForChild("RenderConfig"))
const VerticeFileHelper = require(script.Parent:WaitForChild("VerticeFileHelper"))

-- Configs --
const MIN_MAX_SHAPE_VERTICES = (RenderConfig.MaxShapeVertices or 64) :: number

export type ShapeFace = VerticeFileHelper.ShapeFace
export type ShapeMesh = VerticeFileHelper.ShapeMesh

-- Tables --
local VerticeFile = {}

VerticeFile.IdToShape =
	{ [0] = "Cube", [1] = "Sphere", [2] = "Cylinder", [3] = "Triangle", [4] = "Plane" } :: { [number]: string }
VerticeFile.ShapeToId = { Cube = 0, Sphere = 1, Cylinder = 2, Triangle = 3, Plane = 4 } :: { [string]: number }
VerticeFile.ShapeData = {
	[0] = VerticeFileHelper.BuildCubeMesh(),
	[1] = VerticeFileHelper.BuildSphereMesh(),
	[2] = VerticeFileHelper.BuildCylinderMesh(),
	[3] = VerticeFileHelper.BuildTriangleMesh(),
	[4] = VerticeFileHelper.BuildPlaneMesh(),
} :: { [number]: ShapeMesh }

VerticeFile.MaxShapeVertices = math.max(
	MIN_MAX_SHAPE_VERTICES,
	VerticeFile.ShapeData[0].VertexCount,
	VerticeFile.ShapeData[1].VertexCount,
	VerticeFile.ShapeData[2].VertexCount,
	VerticeFile.ShapeData[3].VertexCount,
	VerticeFile.ShapeData[4].VertexCount
) :: number

-- Functions --

-- ============================================================================
-- 1. SHAPE REGISTRY LOOKUPS
-- ============================================================================

--[=[
	Resolves a shape name to its numeric `ShapeId` (`0` = Cube fallback).

	@param ShapeName string -- Canonical shape name.
	@return number -- Numeric shape identifier (`0..4`).
]=]
function VerticeFile.GetShapeId(ShapeName: string): number
	return VerticeFile.ShapeToId[ShapeName] or 0
end

--[=[
	Returns the prebuilt `ShapeMesh` descriptor for `ShapeId` (`Cube` fallback).

	@param ShapeId number -- Numeric shape identifier (`0..4`).
	@return ShapeMesh -- Precomputed unit shape mesh and flat buffers.
]=]
function VerticeFile.GetShapeData(ShapeId: number): ShapeMesh
	return VerticeFile.ShapeData[ShapeId] or VerticeFile.ShapeData[0]
end

return VerticeFile
