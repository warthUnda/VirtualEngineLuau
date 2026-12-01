--!strict
--!native
--!optimize 2

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Imports --
const RenderConfig =
	require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Configs"):WaitForChild("RenderConfig"))

-- Settings --
const SPHERE_LAT_RINGS = (RenderConfig.SphereLatitudeRings or 6) :: number
const SPHERE_LON_SEGMENTS = (RenderConfig.SphereLongitudeSegments or 10) :: number
const CYLINDER_SEGMENTS = RenderConfig.CylinderSegments :: number
const VERTEX_STRIDE = 12 :: number
const FACE_STRIDE = 40 :: number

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
	FaceCount: number,
	LocalVertices: { vector },
	Faces: { ShapeFace },
	VertexBuffer: buffer,
	FaceBuffer: buffer,
}

export type UnpackedShapeMesh = {
	ShapeId: number,
	Name: string,
	IsAxisAligned: boolean,
	VertexCount: number?,
	FaceCount: number?,
	LocalVertices: { vector },
	Faces: { ShapeFace },
	VertexBuffer: buffer?,
	FaceBuffer: buffer?,
}

-- Variables --
local VerticeFileHelper = {}

-- Functions --

--[=[
	Packs `LocalVertices` (`12B` stride) and `Faces` (`40B` stride) into contiguous flat buffers.
]=]
function VerticeFileHelper.PackMeshBuffers(Mesh: UnpackedShapeMesh): ShapeMesh
	const LocalVertices, Faces = Mesh.LocalVertices, Mesh.Faces
	const VertexCount, FaceCount = #LocalVertices, #Faces

	const VertexBuffer = buffer.create(VertexCount * VERTEX_STRIDE)
	for i = 1, VertexCount do
		const Vert, VOff = LocalVertices[i], (i - 1) * VERTEX_STRIDE
		buffer.writef32(VertexBuffer, VOff, Vert.x)
		buffer.writef32(VertexBuffer, VOff + 4, Vert.y)
		buffer.writef32(VertexBuffer, VOff + 8, Vert.z)
	end

	const FaceBuffer = buffer.create(FaceCount * FACE_STRIDE)
	for i = 1, FaceCount do
		const Face, FOff = Faces[i], (i - 1) * FACE_STRIDE
		const Normal, PointOnFace = Face.Normal, Face.PointOnFace
		buffer.writei16(FaceBuffer, FOff, Face.V0ByteOffset)
		buffer.writei16(FaceBuffer, FOff + 2, Face.V1ByteOffset)
		buffer.writei16(FaceBuffer, FOff + 4, Face.V2ByteOffset)
		buffer.writei16(FaceBuffer, FOff + 6, Face.V3ByteOffset)
		buffer.writef32(FaceBuffer, FOff + 8, Normal.x)
		buffer.writef32(FaceBuffer, FOff + 12, Normal.y)
		buffer.writef32(FaceBuffer, FOff + 16, Normal.z)
		buffer.writef32(FaceBuffer, FOff + 20, PointOnFace.x)
		buffer.writef32(FaceBuffer, FOff + 24, PointOnFace.y)
		buffer.writef32(FaceBuffer, FOff + 28, PointOnFace.z)
		buffer.writef32(FaceBuffer, FOff + 32, Face.PlaneDist)
		buffer.writeu8(FaceBuffer, FOff + 36, Face.UAxisIndex)
		buffer.writeu8(FaceBuffer, FOff + 37, Face.VAxisIndex)
		buffer.writeu16(FaceBuffer, FOff + 38, 0)
	end

	Mesh.VertexCount, Mesh.FaceCount = VertexCount, FaceCount
	Mesh.VertexBuffer, Mesh.FaceBuffer = VertexBuffer, FaceBuffer
	return Mesh :: ShapeMesh
end

--[=[
	Constructs a `ShapeFace` with outward-consistent winding and dominant UV projection axes.
]=]
function VerticeFileHelper.CreateFace(
	LocalVertices: { vector },
	Index0: number,
	Index1: number,
	Index2: number,
	Index3: number?,
	ExplicitNormal: vector?
): ShapeFace
	const V0, V1, V2 = LocalVertices[Index0], LocalVertices[Index1], LocalVertices[Index2]
	const WindingCross = vector.cross(V1 - V0, V2 - V0)
	const OutwardNormal = if ExplicitNormal
		then vector.normalize(ExplicitNormal)
		else (if vector.magnitude(WindingCross) > 1e-6 then vector.normalize(WindingCross) else vector.create(0, 1, 0))

	const AbsX, AbsY, AbsZ = math.abs(OutwardNormal.x), math.abs(OutwardNormal.y), math.abs(OutwardNormal.z)
	local UAxisIndex, VAxisIndex = 1, 2
	if AbsY >= AbsX and AbsY >= AbsZ then
		UAxisIndex, VAxisIndex = 1, 3
	elseif AbsX >= AbsY and AbsX >= AbsZ then
		UAxisIndex, VAxisIndex = 3, 2
	end

	const PlaneDist = vector.dot(V0, OutwardNormal) :: number
	if vector.dot(WindingCross, OutwardNormal) < 0 then
		if Index3 then
			return {
				V0ByteOffset = (Index0 - 1) * 12, V1ByteOffset = (Index3 - 1) * 12,
				V2ByteOffset = (Index2 - 1) * 12, V3ByteOffset = (Index1 - 1) * 12,
				Normal = OutwardNormal, PointOnFace = V0, PlaneDist = PlaneDist,
				UAxisIndex = UAxisIndex, VAxisIndex = VAxisIndex,
			}
		end
		return {
			V0ByteOffset = (Index0 - 1) * 12, V1ByteOffset = (Index2 - 1) * 12,
			V2ByteOffset = (Index1 - 1) * 12, V3ByteOffset = -1,
			Normal = OutwardNormal, PointOnFace = V0, PlaneDist = PlaneDist,
			UAxisIndex = UAxisIndex, VAxisIndex = VAxisIndex,
		}
	end

	return {
		V0ByteOffset = (Index0 - 1) * 12, V1ByteOffset = (Index1 - 1) * 12,
		V2ByteOffset = (Index2 - 1) * 12, V3ByteOffset = if Index3 then (Index3 - 1) * 12 else -1,
		Normal = OutwardNormal, PointOnFace = V0, PlaneDist = PlaneDist,
		UAxisIndex = UAxisIndex, VAxisIndex = VAxisIndex,
	}
end

--[=[
	Builds the unit `Cube` (`ShapeId = 0`) mesh.
]=]
function VerticeFileHelper.BuildCubeMesh(): ShapeMesh
	const LocalVertices = {
		vector.create(-1, -1, 1), vector.create(1, -1, 1), vector.create(1, 1, 1), vector.create(-1, 1, 1),
		vector.create(-1, -1, -1), vector.create(1, -1, -1), vector.create(1, 1, -1), vector.create(-1, 1, -1),
	}
	const Faces = {
		VerticeFileHelper.CreateFace(LocalVertices, 1, 4, 3, 2, vector.create(0, 0, 1)),
		VerticeFileHelper.CreateFace(LocalVertices, 5, 6, 7, 8, vector.create(0, 0, -1)),
		VerticeFileHelper.CreateFace(LocalVertices, 1, 2, 6, 5, vector.create(0, -1, 0)),
		VerticeFileHelper.CreateFace(LocalVertices, 3, 4, 8, 7, vector.create(0, 1, 0)),
		VerticeFileHelper.CreateFace(LocalVertices, 1, 5, 8, 4, vector.create(-1, 0, 0)),
		VerticeFileHelper.CreateFace(LocalVertices, 2, 3, 7, 6, vector.create(1, 0, 0)),
	}
	return VerticeFileHelper.PackMeshBuffers({
		ShapeId = 0, Name = "Cube", IsAxisAligned = true, LocalVertices = LocalVertices, Faces = Faces,
	})
end

--[=[
	Builds the UV `Sphere` (`ShapeId = 1`) mesh.
]=]
function VerticeFileHelper.BuildSphereMesh(): ShapeMesh
	const LatRings, LonSegments = math.max(2, SPHERE_LAT_RINGS), math.max(3, SPHERE_LON_SEGMENTS)
	const LocalVertices = { vector.create(0, 1, 0), vector.create(0, -1, 0) } :: { vector }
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
		const V1, V2 = FirstRingBase + Seg, FirstRingBase + ((Seg + 1) % LonSegments)
		const Normal = vector.normalize(LocalVertices[1] + LocalVertices[V1] + LocalVertices[V2])
		table.insert(Faces, VerticeFileHelper.CreateFace(LocalVertices, 1, V1, V2, nil, Normal))
	end
	for Ring = 1, LatRings - 2 do
		const UpperBase = 3 + (Ring - 1) * LonSegments :: number
		const LowerBase = UpperBase + LonSegments :: number
		for Seg = 0, LonSegments - 1 do
			const NextSeg = (Seg + 1) % LonSegments :: number
			const U0, U1, L0, L1 = UpperBase + Seg, UpperBase + NextSeg, LowerBase + Seg, LowerBase + NextSeg
			const Normal = vector.normalize(LocalVertices[U0] + LocalVertices[U1] + LocalVertices[L1] + LocalVertices[L0])
			table.insert(Faces, VerticeFileHelper.CreateFace(LocalVertices, L0, U0, U1, L1, Normal))
		end
	end
	const LastRingBase = 3 + (LatRings - 2) * LonSegments :: number
	for Seg = 0, LonSegments - 1 do
		const V1, V2 = LastRingBase + Seg, LastRingBase + ((Seg + 1) % LonSegments)
		const Normal = vector.normalize(LocalVertices[2] + LocalVertices[V1] + LocalVertices[V2])
		table.insert(Faces, VerticeFileHelper.CreateFace(LocalVertices, 2, V2, V1, nil, Normal))
	end

	return VerticeFileHelper.PackMeshBuffers({
		ShapeId = 1, Name = "Sphere", IsAxisAligned = false, LocalVertices = LocalVertices, Faces = Faces,
	})
end

--[=[
	Builds the unit `Cylinder` (`ShapeId = 2`) mesh.
]=]
function VerticeFileHelper.BuildCylinderMesh(): ShapeMesh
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
		const Top0, Top1, Bot0, Bot1 = 1 + Seg, 1 + NextSeg, Segments + 1 + Seg, Segments + 1 + NextSeg
		const MidNormal = vector.normalize(
			vector.create(LocalVertices[Top0].x + LocalVertices[Top1].x, 0, LocalVertices[Top0].z + LocalVertices[Top1].z)
		)
		table.insert(Faces, VerticeFileHelper.CreateFace(LocalVertices, Bot0, Top0, Top1, Bot1, MidNormal))
	end
	const TopNormal, BottomNormal = vector.create(0, 1, 0), vector.create(0, -1, 0)
	for Seg = 2, Segments - 1 do
		table.insert(Faces, VerticeFileHelper.CreateFace(LocalVertices, 1, Seg, Seg + 1, nil, TopNormal))
		table.insert(Faces, VerticeFileHelper.CreateFace(LocalVertices, Segments + 1, Segments + Seg + 1, Segments + Seg, nil, BottomNormal))
	end
	return VerticeFileHelper.PackMeshBuffers({
		ShapeId = 2, Name = "Cylinder", IsAxisAligned = false, LocalVertices = LocalVertices, Faces = Faces,
	})
end

--[=[
	Builds the wedge `Triangle` (`ShapeId = 3`) mesh.
]=]
function VerticeFileHelper.BuildTriangleMesh(): ShapeMesh
	const LocalVertices = {
		vector.create(-1, -1, 1), vector.create(1, -1, 1), vector.create(1, 1, 1),
		vector.create(-1, 1, 1), vector.create(-1, -1, -1), vector.create(1, -1, -1),
	}
	const Faces = {
		VerticeFileHelper.CreateFace(LocalVertices, 1, 4, 3, 2, vector.create(0, 0, 1)),
		VerticeFileHelper.CreateFace(LocalVertices, 1, 2, 6, 5, vector.create(0, -1, 0)),
		VerticeFileHelper.CreateFace(LocalVertices, 5, 6, 3, 4, vector.normalize(vector.create(0, 1, -1))),
		VerticeFileHelper.CreateFace(LocalVertices, 1, 5, 4, nil, vector.create(-1, 0, 0)),
		VerticeFileHelper.CreateFace(LocalVertices, 2, 3, 6, nil, vector.create(1, 0, 0)),
	}
	return VerticeFileHelper.PackMeshBuffers({
		ShapeId = 3, Name = "Triangle", IsAxisAligned = false, LocalVertices = LocalVertices, Faces = Faces,
	})
end

--[=[
	Builds the double-sided `Plane` (`ShapeId = 4`) mesh.
]=]
function VerticeFileHelper.BuildPlaneMesh(): ShapeMesh
	const LocalVertices = {
		vector.create(-1, 0, 1), vector.create(1, 0, 1), vector.create(1, 0, -1), vector.create(-1, 0, -1),
	}
	const Faces = {
		VerticeFileHelper.CreateFace(LocalVertices, 2, 1, 4, 3, vector.create(0, 1, 0)),
		VerticeFileHelper.CreateFace(LocalVertices, 1, 2, 3, 4, vector.create(0, -1, 0)),
	}
	return VerticeFileHelper.PackMeshBuffers({
		ShapeId = 4, Name = "Plane", IsAxisAligned = true, LocalVertices = LocalVertices, Faces = Faces,
	})
end

return VerticeFileHelper
