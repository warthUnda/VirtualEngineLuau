--!strict
--!native
--!optimize 2

--[=[
	@class RenderMath
	Camera-space OBB frustum/sub-pixel culling, direct AllInside projection,
	guard-band face clipping, and batch triangle rasterization.
]=]

const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

const RenderConfig =
	require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Configs"):WaitForChild("RenderConfig"))
const MathModule = require(script.Parent:WaitForChild("MathModule"))
const ClipPolygonHelper = require(script.Parent:WaitForChild("ClipPolygonHelper"))
const TileRasterizerMath = require(script.Parent:WaitForChild("TileRasterizerMath"))

const NEAR_CLIP = RenderConfig.RenderNearClip :: number
const FAR_CLIP = RenderConfig.RenderFarClip :: number
const GUARD_BAND_SCALE = RenderConfig.GuardBandScale :: number
const BUFFER_LAYOUT_SIZE = RenderConfig.RenderBufferLayoutSize :: number

export type CameraFrame = {
	Pos: vector,
	Right: vector,
	Up: vector,
	Look: vector,
	CamColX: vector?,
	CamColY: vector?,
	CamColZ: vector?,
	FocalLength: number,
	GuardBandX: number,
	GuardBandY: number,
	Width: number,
	Height: number,
	HalfWidth: number,
	HalfHeight: number,
	PlaneLeft: vector,
	PlaneRight: vector,
	PlaneBottom: vector,
	PlaneTop: vector,
}

export type ClipScratch = ClipPolygonHelper.ClipScratch

local RenderMath = {
	RasterizeBandDual = TileRasterizerMath.RasterizeBandDual,
	ClipAndProjectFace = ClipPolygonHelper.ClipAndProjectFace,
}

--[=[
	Transforms procedural shape vertices into camera space (or directly projects
	when `AllInside`) using VirtualEngine's `[Right, Up, Look]` Direction layout.
]=]
function RenderMath.TransformShapeCameraVertices(
	PositionBuffer: buffer,
	DirectionsBuffer: buffer,
	SizeBuffer: buffer,
	ComponentOffset: number,
	DirectionOffset: number,
	LocalVertices: { vector },
	VertexCount: number,
	CameraVertices: buffer,
	CamPos: vector,
	CamRight: vector,
	CamUp: vector,
	CamLook: vector,
	SunVec: vector,
	GuardBandX: number?,
	GuardBandY: number?,
	ProjOutBuf: buffer?,
	FocalLength: number?,
	HalfW: number?,
	HalfH: number?
): (boolean, vector, vector, vector, boolean)
	const HalfSize = vector.create(
		buffer.readf32(SizeBuffer, ComponentOffset) * 0.5,
		buffer.readf32(SizeBuffer, ComponentOffset + 4) * 0.5,
		buffer.readf32(SizeBuffer, ComponentOffset + 8) * 0.5
	)
	if HalfSize.x <= 0 or HalfSize.y <= 0 or HalfSize.z <= 0 then
		return false, vector.zero, vector.zero, vector.zero, false
	end

	const PartPosition = vector.create(
		buffer.readf32(PositionBuffer, ComponentOffset),
		buffer.readf32(PositionBuffer, ComponentOffset + 4),
		buffer.readf32(PositionBuffer, ComponentOffset + 8)
	)
	const RelativePosition = PartPosition - CamPos
	const CameraSpaceCenterZ = vector.dot(RelativePosition, CamLook) :: number

	const RightAxis = vector.create(
		buffer.readf32(DirectionsBuffer, DirectionOffset),
		buffer.readf32(DirectionsBuffer, DirectionOffset + 4),
		buffer.readf32(DirectionsBuffer, DirectionOffset + 8)
	)
	const UpAxis = vector.create(
		buffer.readf32(DirectionsBuffer, DirectionOffset + 12),
		buffer.readf32(DirectionsBuffer, DirectionOffset + 16),
		buffer.readf32(DirectionsBuffer, DirectionOffset + 20)
	)
	const LookAxis = vector.create(
		buffer.readf32(DirectionsBuffer, DirectionOffset + 24),
		buffer.readf32(DirectionsBuffer, DirectionOffset + 28),
		buffer.readf32(DirectionsBuffer, DirectionOffset + 32)
	)

	const WorldRightAxis = RightAxis * HalfSize.x
	const WorldUpAxis = UpAxis * HalfSize.y
	const WorldLookAxis = LookAxis * HalfSize.z

	const RightAxisCameraZ = vector.dot(WorldRightAxis, CamLook) :: number
	const UpAxisCameraZ = vector.dot(WorldUpAxis, CamLook) :: number
	const LookAxisCameraZ = vector.dot(WorldLookAxis, CamLook) :: number
	const CameraSpaceExtentZ = math.abs(RightAxisCameraZ) + math.abs(UpAxisCameraZ) + math.abs(LookAxisCameraZ) :: number

	const MaxDepthZ = CameraSpaceCenterZ + CameraSpaceExtentZ :: number
	const MinDepthZ = CameraSpaceCenterZ - CameraSpaceExtentZ :: number
	if MaxDepthZ < NEAR_CLIP or MinDepthZ > FAR_CLIP then
		return false, vector.zero, vector.zero, vector.zero, false
	end

	const CenterX = vector.dot(RelativePosition, CamRight) :: number
	const CenterY = vector.dot(RelativePosition, CamUp) :: number
	const CameraSpaceCenter = vector.create(CenterX, CenterY, CameraSpaceCenterZ)
	const CameraSpaceRightAxis =
		vector.create(vector.dot(WorldRightAxis, CamRight), vector.dot(WorldRightAxis, CamUp), RightAxisCameraZ)
	const CameraSpaceUpAxis =
		vector.create(vector.dot(WorldUpAxis, CamRight), vector.dot(WorldUpAxis, CamUp), UpAxisCameraZ)
	const CameraSpaceLookAxis =
		vector.create(vector.dot(WorldLookAxis, CamRight), vector.dot(WorldLookAxis, CamUp), LookAxisCameraZ)

	local AllInside = false :: boolean
	if GuardBandX and GuardBandY then
		const ClampedMaxDepth = math.max(MaxDepthZ, NEAR_CLIP) :: number
		const ExtentX =
			math.abs(CameraSpaceRightAxis.x) + math.abs(CameraSpaceUpAxis.x) + math.abs(CameraSpaceLookAxis.x) :: number
		const HalfFrustumX = ClampedMaxDepth * GuardBandX :: number
		if CenterX + ExtentX < -HalfFrustumX or CenterX - ExtentX > HalfFrustumX then
			return false, vector.zero, vector.zero, vector.zero, false
		end

		const ExtentY =
			math.abs(CameraSpaceRightAxis.y) + math.abs(CameraSpaceUpAxis.y) + math.abs(CameraSpaceLookAxis.y) :: number
		const HalfFrustumY = ClampedMaxDepth * GuardBandY :: number
		if CenterY + ExtentY < -HalfFrustumY or CenterY - ExtentY > HalfFrustumY then
			return false, vector.zero, vector.zero, vector.zero, false
		end

		if FocalLength ~= nil and MinDepthZ >= NEAR_CLIP then
			const SubPixelLimit = 0.25 * MinDepthZ :: number
			if ExtentX * FocalLength < SubPixelLimit and ExtentY * FocalLength < SubPixelLimit then
				return false, vector.zero, vector.zero, vector.zero, false
			end
		end

		if
			MinDepthZ >= NEAR_CLIP
			and MaxDepthZ <= FAR_CLIP
			and (math.abs(CenterX) + ExtentX) <= MinDepthZ * GuardBandX
			and (math.abs(CenterY) + ExtentY) <= MinDepthZ * GuardBandY
		then
			AllInside = true
		end
	end

	if AllInside and ProjOutBuf ~= nil and FocalLength ~= nil and HalfW ~= nil and HalfH ~= nil then
		for VertexIndex = 1, VertexCount do
			const LocalVertex = LocalVertices[VertexIndex]
			const VertexOffset = (VertexIndex - 1) * 12 :: number
			const CamV = CameraSpaceCenter
				+ CameraSpaceRightAxis * LocalVertex.x
				+ CameraSpaceUpAxis * LocalVertex.y
				+ CameraSpaceLookAxis * LocalVertex.z
			const IZ = 1 / CamV.z :: number
			const Sc = IZ * FocalLength :: number
			buffer.writef32(ProjOutBuf, VertexOffset, math.floor(CamV.x * Sc + HalfW))
			buffer.writef32(ProjOutBuf, VertexOffset + 4, math.floor(-CamV.y * Sc + HalfH))
			buffer.writef32(ProjOutBuf, VertexOffset + 8, IZ)
		end
	else
		for VertexIndex = 1, VertexCount do
			const LocalVertex = LocalVertices[VertexIndex]
			const VertexOffset = (VertexIndex - 1) * 12 :: number
			const CamV = CameraSpaceCenter
				+ CameraSpaceRightAxis * LocalVertex.x
				+ CameraSpaceUpAxis * LocalVertex.y
				+ CameraSpaceLookAxis * LocalVertex.z
			buffer.writef32(CameraVertices, VertexOffset, CamV.x)
			buffer.writef32(CameraVertices, VertexOffset + 4, CamV.y)
			buffer.writef32(CameraVertices, VertexOffset + 8, CamV.z)
		end
	end

	const LocalCameraPos = vector.create(
		-vector.dot(RelativePosition, RightAxis),
		-vector.dot(RelativePosition, UpAxis),
		-vector.dot(RelativePosition, LookAxis)
	)
	const LocalSun = vector.create(vector.dot(RightAxis, SunVec), vector.dot(UpAxis, SunVec), vector.dot(LookAxis, SunVec))

	return true, LocalCameraPos, HalfSize, LocalSun, AllInside
end

function RenderMath.GetProjectionParameters(FovY: number, WIDTH: number, HEIGHT: number): (number, number, number)
	const FocalLength = (HEIGHT * 0.5) / math.tan(math.rad(FovY) * 0.5) :: number
	const GuardBandX = (WIDTH * 0.5 * GUARD_BAND_SCALE) / FocalLength :: number
	const GuardBandY = (HEIGHT * 0.5 * GUARD_BAND_SCALE) / FocalLength :: number
	return FocalLength, GuardBandX, GuardBandY
end

function RenderMath.DrawTriangleBatch(
	RenderBuffer: buffer,
	ByteCount: number,
	TextureBuffers: { [number]: buffer },
	TextureWidth: number,
	TextureHeight: number,
	WIDTH: number,
	HEIGHT: number,
	PixelBuffer: buffer,
	ZBuffer: buffer,
	BandStartY: number?,
	BandEndY: number?
): (number, number)
	const RowStride = WIDTH * 4 :: number
	const RasterizeSpan = MathModule.RasterizeTriangleSpan
	local DirtyMinY, DirtyMaxY = HEIGHT, -1
	local ReadOffset = 0 :: number

	while ReadOffset < ByteCount do
		const TextureId = buffer.readu32(RenderBuffer, ReadOffset + 52) :: number
		const TriTexBuf: buffer? = if TextureId > 0 then TextureBuffers[TextureId] else nil
		local TriMinY: number, TriMaxY: number
		if TriTexBuf then
			TriMinY, TriMaxY = RasterizeSpan(
				buffer.readi16(RenderBuffer, ReadOffset), buffer.readi16(RenderBuffer, ReadOffset + 2),
				buffer.readf32(RenderBuffer, ReadOffset + 4), buffer.readf32(RenderBuffer, ReadOffset + 8), buffer.readf32(RenderBuffer, ReadOffset + 12),
				buffer.readi16(RenderBuffer, ReadOffset + 16), buffer.readi16(RenderBuffer, ReadOffset + 18),
				buffer.readf32(RenderBuffer, ReadOffset + 20), buffer.readf32(RenderBuffer, ReadOffset + 24), buffer.readf32(RenderBuffer, ReadOffset + 28),
				buffer.readi16(RenderBuffer, ReadOffset + 32), buffer.readi16(RenderBuffer, ReadOffset + 34),
				buffer.readf32(RenderBuffer, ReadOffset + 36), buffer.readf32(RenderBuffer, ReadOffset + 40), buffer.readf32(RenderBuffer, ReadOffset + 44),
				buffer.readu32(RenderBuffer, ReadOffset + 48), TriTexBuf, TextureWidth, TextureHeight,
				WIDTH, HEIGHT, RowStride, PixelBuffer, ZBuffer, BandStartY, BandEndY
			)
		else
			TriMinY, TriMaxY = RasterizeSpan(
				buffer.readi16(RenderBuffer, ReadOffset), buffer.readi16(RenderBuffer, ReadOffset + 2),
				buffer.readf32(RenderBuffer, ReadOffset + 4), 0, 0,
				buffer.readi16(RenderBuffer, ReadOffset + 16), buffer.readi16(RenderBuffer, ReadOffset + 18),
				buffer.readf32(RenderBuffer, ReadOffset + 20), 0, 0,
				buffer.readi16(RenderBuffer, ReadOffset + 32), buffer.readi16(RenderBuffer, ReadOffset + 34),
				buffer.readf32(RenderBuffer, ReadOffset + 36), 0, 0,
				buffer.readu32(RenderBuffer, ReadOffset + 48), nil, TextureWidth, TextureHeight,
				WIDTH, HEIGHT, RowStride, PixelBuffer, ZBuffer, BandStartY, BandEndY
			)
		end

		if TriMinY < DirtyMinY then DirtyMinY = TriMinY end
		if TriMaxY > DirtyMaxY then DirtyMaxY = TriMaxY end
		ReadOffset += BUFFER_LAYOUT_SIZE
	end

	return DirtyMinY, DirtyMaxY
end

return RenderMath
