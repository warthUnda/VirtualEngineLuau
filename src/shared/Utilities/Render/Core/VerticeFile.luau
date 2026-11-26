--!strict
--!native
--!optimize 2

--[=[
	@class VerticeFile
	Shape registry and unit primitive mesh builders mapping 3-bit ECS ShapeIds
	(0=Cube, 1=Sphere, 2=Cylinder, 3=Triangle, 4=Plane) to prebuilt local vertices
	and winding-verified faces.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Libraries --
const SystemsConfigs = require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("SystemsConfigs"))

-- Configs --
const SPHERE_LAT_RINGS = (SystemsConfigs.SphereLatitudeRings or 6) :: number
const SPHERE_LON_SEGMENTS = (SystemsConfigs.SphereLongitudeSegments or 10) :: number
const CYLINDER_SEGMENTS = (SystemsConfigs.CylinderSegments or 12) :: number
const MIN_MAX_SHAPE_VERTICES = (SystemsConfigs.MaxShapeVertices or 64) :: number

export type ShapeFace = {
	V0ByteOffset: number,
	V1ByteOffset: number,
	V2ByteOffset: number,
	V3ByteOffset: number,
	Normal: vector,
	PointOnFace: vector,
	PlaneDist: number,
	UAxisIndex: number,
	VAxisIndex: number,
}

export type ShapeMesh = {
	ShapeId: number,
	Name: string,
	IsAxisAligned: boolean,
	VertexCount: number,
	LocalVertices: { vector },
	Faces: { ShapeFace },
}

-- Local Functions --

local function createFace(
	LocalVertices: { vector },
	Index0: number,
	Index1: number,
	Index2: number,
	Index3: number?,
	ExplicitNormal: vector?
): ShapeFace
	const V0 = LocalVertices[Index0]
	const V1 = LocalVertices[Index1]
	const V2 = LocalVertices[Index2]

	const WindingCross = vector.cross(V2 - V0, V1 - V0)
	const OutwardNormal = if ExplicitNormal
		then vector.normalize(ExplicitNormal)
		else (if vector.magnitude(WindingCross) > 1e-6 then vector.normalize(WindingCross) else vector.create(0, 1, 0))

	const AbsX = math.abs(OutwardNormal.x) :: number
	const AbsY = math.abs(OutwardNormal.y) :: number
	const AbsZ = math.abs(OutwardNormal.z) :: number
	local UAxisIndex = 1 :: number
	local VAxisIndex = 2 :: number
	if AbsY >= AbsX and AbsY >= AbsZ then
		UAxisIndex, VAxisIndex = 1, 3
	elseif AbsX >= AbsY and AbsX >= AbsZ then
		UAxisIndex, VAxisIndex = 3, 2
	end

	const PlaneDist = vector.dot(V0, OutwardNormal) :: number
	if vector.dot(WindingCross, OutwardNormal) < 0 then
		if Index3 then
			return {
				V0ByteOffset = (Index0 - 1) * 12,
				V1ByteOffset = (Index3 - 1) * 12,
				V2ByteOffset = (Index2 - 1) * 12,
				V3ByteOffset = (Index1 - 1) * 12,
				Normal = OutwardNormal,
				PointOnFace = V0,
				PlaneDist = PlaneDist,
				UAxisIndex = UAxisIndex,
				VAxisIndex = VAxisIndex,
			}
		end
		return {
			V0ByteOffset = (Index0 - 1) * 12,
			V1ByteOffset = (Index2 - 1) * 12,
			V2ByteOffset = (Index1 - 1) * 12,
			V3ByteOffset = -1,
			Normal = OutwardNormal,
			PointOnFace = V0,
			PlaneDist = PlaneDist,
			UAxisIndex = UAxisIndex,
			VAxisIndex = VAxisIndex,
		}
	end

	return {
		V0ByteOffset = (Index0 - 1) * 12,
		V1ByteOffset = (Index1 - 1) * 12,
		V2ByteOffset = (Index2 - 1) * 12,
		V3ByteOffset = if Index3 then (Index3 - 1) * 12 else -1,
		Normal = OutwardNormal,
		PointOnFace = V0,
		PlaneDist = PlaneDist,
		UAxisIndex = UAxisIndex,
		VAxisIndex = VAxisIndex,
	}
end

local function buildCubeMesh(): ShapeMesh
	const LocalVertices = {
		vector.create(-1, -1, 1),
		vector.create(1, -1, 1),
		vector.create(1, 1, 1),
		vector.create(-1, 1, 1),
		vector.create(-1, -1, -1),
		vector.create(1, -1, -1),
		vector.create(1, 1, -1),
		vector.create(-1, 1, -1),
	}
	const Faces = {
		createFace(LocalVertices, 1, 4, 3, 2, vector.create(0, 0, 1)),
		createFace(LocalVertices, 5, 6, 7, 8, vector.create(0, 0, -1)),
		createFace(LocalVertices, 1, 2, 6, 5, vector.create(0, -1, 0)),
		createFace(LocalVertices, 3, 4, 8, 7, vector.create(0, 1, 0)),
		createFace(LocalVertices, 1, 5, 8, 4, vector.create(-1, 0, 0)),
		createFace(LocalVertices, 2, 3, 7, 6, vector.create(1, 0, 0)),
	}
	return {
		ShapeId = 0,
		Name = "Cube",
		IsAxisAligned = true,
		VertexCount = #LocalVertices,
		LocalVertices = LocalVertices,
		Faces = Faces,
	}
end

local function buildSphereMesh(): ShapeMesh
	const LatRings = math.max(2, SPHERE_LAT_RINGS) :: number
	const LonSegments = math.max(3, SPHERE_LON_SEGMENTS) :: number
	const LocalVertices = {
		vector.create(0, 1, 0),
		vector.create(0, -1, 0),
	} :: { vector }
	const Faces = {} :: { ShapeFace }

	for Ring = 1, LatRings - 1 do
		const Phi = (Ring / LatRings) * math.pi :: number
		const SinPhi, CosPhi = math.sin(Phi), math.cos(Phi)
		for Seg = 0, LonSegments - 1 do
			const Theta = (Seg / LonSegments) * (math.pi * 2) :: number
			table.insert(LocalVertices, vector.create(SinPhi * math.cos(Theta), CosPhi, SinPhi * math.sin(Theta)))
		end
	end

	const FirstRingBase = 3 :: number
	for Seg = 0, LonSegments - 1 do
		const NextSeg = (Seg + 1) % LonSegments :: number
		const V1, V2 = FirstRingBase + Seg, FirstRingBase + NextSeg
		table.insert(Faces, createFace(LocalVertices, 1, V1, V2, nil, vector.normalize(LocalVertices[1] + LocalVertices[V1] + LocalVertices[V2])))
	end

	for Ring = 1, LatRings - 2 do
		const UpperRingBase = 3 + (Ring - 1) * LonSegments :: number
		const LowerRingBase = UpperRingBase + LonSegments :: number
		for Seg = 0, LonSegments - 1 do
			const NextSeg = (Seg + 1) % LonSegments :: number
			const U0, U1 = UpperRingBase + Seg, UpperRingBase + NextSeg
			const L0, L1 = LowerRingBase + Seg, LowerRingBase + NextSeg
			const AvgNormal = vector.normalize(LocalVertices[U0] + LocalVertices[U1] + LocalVertices[L1] + LocalVertices[L0])
			table.insert(Faces, createFace(LocalVertices, L0, U0, U1, L1, AvgNormal))
		end
	end

	const LastRingBase = 3 + (LatRings - 2) * LonSegments :: number
	for Seg = 0, LonSegments - 1 do
		const NextSeg = (Seg + 1) % LonSegments :: number
		const V1, V2 = LastRingBase + Seg, LastRingBase + NextSeg
		table.insert(Faces, createFace(LocalVertices, 2, V2, V1, nil, vector.normalize(LocalVertices[2] + LocalVertices[V1] + LocalVertices[V2])))
	end

	return {
		ShapeId = 1,
		Name = "Sphere",
		IsAxisAligned = false,
		VertexCount = #LocalVertices,
		LocalVertices = LocalVertices,
		Faces = Faces,
	}
end

local function buildCylinderMesh(): ShapeMesh
	const Segments = math.max(3, CYLINDER_SEGMENTS) :: number
	const LocalVertices = {} :: { vector }
	const Faces = {} :: { ShapeFace }

	for Seg = 0, Segments - 1 do
		const Theta = (Seg / Segments) * (math.pi * 2) :: number
		table.insert(LocalVertices, vector.create(math.cos(Theta), 1, math.sin(Theta)))
	end
	for Seg = 0, Segments - 1 do
		const Theta = (Seg / Segments) * (math.pi * 2) :: number
		table.insert(LocalVertices, vector.create(math.cos(Theta), -1, math.sin(Theta)))
	end

	for Seg = 0, Segments - 1 do
		const NextSeg = (Seg + 1) % Segments :: number
		const Top0, Top1 = 1 + Seg, 1 + NextSeg
		const Bot0, Bot1 = Segments + 1 + Seg, Segments + 1 + NextSeg
		const MidNormal = vector.normalize(
			vector.create(LocalVertices[Top0].x + LocalVertices[Top1].x, 0, LocalVertices[Top0].z + LocalVertices[Top1].z)
		)
		table.insert(Faces, createFace(LocalVertices, Bot0, Top0, Top1, Bot1, MidNormal))
	end

	const TopNormal, BottomNormal = vector.create(0, 1, 0), vector.create(0, -1, 0)
	for Seg = 2, Segments - 1 do
		table.insert(Faces, createFace(LocalVertices, 1, Seg, Seg + 1, nil, TopNormal))
		table.insert(Faces, createFace(LocalVertices, Segments + 1, Segments + Seg + 1, Segments + Seg, nil, BottomNormal))
	end

	return {
		ShapeId = 2,
		Name = "Cylinder",
		IsAxisAligned = false,
		VertexCount = #LocalVertices,
		LocalVertices = LocalVertices,
		Faces = Faces,
	}
end

local function buildTriangleMesh(): ShapeMesh
	const LocalVertices = {
		vector.create(-1, -1, 1),
		vector.create(1, -1, 1),
		vector.create(1, 1, 1),
		vector.create(-1, 1, 1),
		vector.create(-1, -1, -1),
		vector.create(1, -1, -1),
	}
	const SlopeNormal = vector.normalize(vector.create(0, 1, -1))
	const Faces = {
		createFace(LocalVertices, 1, 4, 3, 2, vector.create(0, 0, 1)),
		createFace(LocalVertices, 1, 2, 6, 5, vector.create(0, -1, 0)),
		createFace(LocalVertices, 5, 6, 3, 4, SlopeNormal),
		createFace(LocalVertices, 1, 5, 4, nil, vector.create(-1, 0, 0)),
		createFace(LocalVertices, 2, 3, 6, nil, vector.create(1, 0, 0)),
	}
	return {
		ShapeId = 3,
		Name = "Triangle",
		IsAxisAligned = false,
		VertexCount = #LocalVertices,
		LocalVertices = LocalVertices,
		Faces = Faces,
	}
end

local function buildPlaneMesh(): ShapeMesh
	const LocalVertices = {
		vector.create(-1, 0, 1),
		vector.create(1, 0, 1),
		vector.create(1, 0, -1),
		vector.create(-1, 0, -1),
	}
	const Faces = {
		createFace(LocalVertices, 2, 1, 4, 3, vector.create(0, 1, 0)),
		createFace(LocalVertices, 1, 2, 3, 4, vector.create(0, -1, 0)),
	}
	return {
		ShapeId = 4,
		Name = "Plane",
		IsAxisAligned = true,
		VertexCount = #LocalVertices,
		LocalVertices = LocalVertices,
		Faces = Faces,
	}
end

-- Tables --
local VerticeFile = {}

VerticeFile.IdToShape = {
	[0] = "Cube",
	[1] = "Sphere",
	[2] = "Cylinder",
	[3] = "Triangle",
	[4] = "Plane",
} :: { [number]: string }

VerticeFile.ShapeToId = {
	Cube = 0,
	Sphere = 1,
	Cylinder = 2,
	Triangle = 3,
	Plane = 4,
} :: { [string]: number }

VerticeFile.ShapeData = {
	[0] = buildCubeMesh(),
	[1] = buildSphereMesh(),
	[2] = buildCylinderMesh(),
	[3] = buildTriangleMesh(),
	[4] = buildPlaneMesh(),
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
-- 1. SHAPE LOOKUP ACCESSORS
-- ============================================================================

--[=[
	Translates a 3-bit ECS ShapeId into its shape name.
	@param ShapeId number -- 3-bit shape ID (0 = Cube, 1 = Sphere, 2 = Cylinder, 3 = Triangle, 4 = Plane).
	@return string -- Shape name (defaults to "Cube" if unknown).
]=]
function VerticeFile.GetShapeName(ShapeId: number): string
	return VerticeFile.IdToShape[ShapeId] or "Cube"
end

--[=[
	Translates a shape name into its 3-bit ECS ShapeId.
	@param ShapeName string -- Shape name ("Cube", "Sphere", "Cylinder", "Triangle", "Plane").
	@return number -- 3-bit shape ID (defaults to 0 / Cube if unknown).
]=]
function VerticeFile.GetShapeId(ShapeName: string): number
	return VerticeFile.ShapeToId[ShapeName] or 0
end

--[=[
	Retrieves the prebuilt local vertex and face mesh data for a 3-bit ECS ShapeId from the ShapeData hashmap.
	@param ShapeId number -- 3-bit shape ID (0-4).
	@return ShapeMesh -- Prebuilt shape vertex/face definition (falls back to Cube if unknown).
]=]
function VerticeFile.GetShapeData(ShapeId: number): ShapeMesh
	return VerticeFile.ShapeData[ShapeId] or VerticeFile.ShapeData[0]
end

return VerticeFile
