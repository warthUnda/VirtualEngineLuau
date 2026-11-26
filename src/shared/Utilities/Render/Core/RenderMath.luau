--!strict
--!native
--!optimize 2

--[=[
	@class RenderMath
	Core geometry transform, projection parameter, outcode-masked Sutherland-Hodgman
	polygon clipping, and rasterizer dispatch facade.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage")

-- Libraries --
const SystemsConfigs = require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("SystemsConfigs"))
const MathModule = require(script.Parent.MathModule)
const TileRasterizerMath = require(script.Parent.TileRasterizerMath)

-- Configs --
const NEAR_CLIP = SystemsConfigs.RenderNearClip :: number
const FAR_CLIP = SystemsConfigs.RenderFarClip :: number
const GUARD_BAND_SCALE = SystemsConfigs.GuardBandScale :: number
const BUFFER_LAYOUT_SIZE = SystemsConfigs.RenderBufferLayoutSize :: number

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

export type ClipScratch = {
	ScreenVertices: buffer,
	ProjectedVertices: buffer,
	ClipBufferA: buffer,
	ClipBufferB: buffer,
}

-- Tables --
local RenderMath = {
	RasterizeBandDual = TileRasterizerMath.RasterizeBandDual,
}

-- Local Functions --

local function computeOutcode(X: number, Y: number, Z: number, GuardX: number, GuardY: number): number
	return (if Z < NEAR_CLIP then 1 else 0)
		+ (if Z > FAR_CLIP then 2 else 0)
		+ (if X < -GuardX * Z then 4 else 0)
		+ (if X > GuardX * Z then 8 else 0)
		+ (if Y < -GuardY * Z then 16 else 0)
		+ (if Y > GuardY * Z then 32 else 0)
end

local function writeProjectedVertex(
	OutBuf: buffer,
	Offset: number,
	X: number, Y: number, InvZ: number,
	U: number, V: number,
	FocalLength: number, HalfW: number, HalfH: number
)
	const Scale = InvZ * FocalLength :: number
	buffer.writef32(OutBuf, Offset, math.floor(X * Scale + HalfW))
	buffer.writef32(OutBuf, Offset + 4, math.floor(-Y * Scale + HalfH))
	buffer.writef32(OutBuf, Offset + 8, InvZ)
	buffer.writef32(OutBuf, Offset + 12, U)
	buffer.writef32(OutBuf, Offset + 16, V)
end

local function writeProjectedPosOnly(
	OutBuf: buffer,
	Offset: number,
	X: number, Y: number, InvZ: number,
	FocalLength: number, HalfW: number, HalfH: number
)
	const Scale = InvZ * FocalLength :: number
	buffer.writef32(OutBuf, Offset, math.floor(X * Scale + HalfW))
	buffer.writef32(OutBuf, Offset + 4, math.floor(-Y * Scale + HalfH))
	buffer.writef32(OutBuf, Offset + 8, InvZ)
end

-- PlaneKind: 1=Near (Z-Near), 2=Far (Far-Z), 3=Left (X+G*Z), 4=Right (G*Z-X), 5=Bot (Y+G*Z), 6=Top (G*Z-Y)
local function clipPlaneXYZ(
	Input: buffer, InputCount: number, Output: buffer,
	PlaneKind: number, Param: number
): number
	if InputCount == 0 then return 0 end
	local OutputCount = 0 :: number
	const LastOff = (InputCount - 1) * 12 :: number
	local PrevX = buffer.readf32(Input, LastOff) :: number
	local PrevY = buffer.readf32(Input, LastOff + 4) :: number
	local PrevZ = buffer.readf32(Input, LastOff + 8) :: number
	local PrevDist = if PlaneKind == 1 then (PrevZ - Param)
		elseif PlaneKind == 2 then (Param - PrevZ)
		elseif PlaneKind == 3 then (PrevX + PrevZ * Param)
		elseif PlaneKind == 4 then (PrevZ * Param - PrevX)
		elseif PlaneKind == 5 then (PrevY + PrevZ * Param)
		else (PrevZ * Param - PrevY) :: number

	for i = 0, InputCount - 1 do
		const ReadOff = i * 12 :: number
		const CurX = buffer.readf32(Input, ReadOff) :: number
		const CurY = buffer.readf32(Input, ReadOff + 4) :: number
		const CurZ = buffer.readf32(Input, ReadOff + 8) :: number
		const CurDist = if PlaneKind == 1 then (CurZ - Param)
			elseif PlaneKind == 2 then (Param - CurZ)
			elseif PlaneKind == 3 then (CurX + CurZ * Param)
			elseif PlaneKind == 4 then (CurZ * Param - CurX)
			elseif PlaneKind == 5 then (CurY + CurZ * Param)
			else (CurZ * Param - CurY) :: number
		const PrevIn = PrevDist >= 0 :: boolean
		const CurIn = CurDist >= 0 :: boolean

		if PrevIn ~= CurIn then
			const T = PrevDist / (PrevDist - CurDist) :: number
			const WriteOff = OutputCount * 12 :: number
			buffer.writef32(Output, WriteOff, PrevX + (CurX - PrevX) * T)
			buffer.writef32(Output, WriteOff + 4, PrevY + (CurY - PrevY) * T)
			buffer.writef32(Output, WriteOff + 8, PrevZ + (CurZ - PrevZ) * T)
			OutputCount += 1
		end
		if CurIn then
			const WriteOff = OutputCount * 12 :: number
			buffer.writef32(Output, WriteOff, CurX)
			buffer.writef32(Output, WriteOff + 4, CurY)
			buffer.writef32(Output, WriteOff + 8, CurZ)
			OutputCount += 1
		end
		PrevX, PrevY, PrevZ, PrevDist = CurX, CurY, CurZ, CurDist
	end
	return OutputCount
end

local function clipPlaneXYZUV(
	Input: buffer, InputCount: number, Output: buffer,
	PlaneKind: number, Param: number
): number
	if InputCount == 0 then return 0 end
	local OutputCount = 0 :: number
	const LastOff = (InputCount - 1) * 24 :: number
	local PrevX = buffer.readf32(Input, LastOff) :: number
	local PrevY = buffer.readf32(Input, LastOff + 4) :: number
	local PrevZ = buffer.readf32(Input, LastOff + 8) :: number
	local PrevU = buffer.readf32(Input, LastOff + 12) :: number
	local PrevV = buffer.readf32(Input, LastOff + 16) :: number
	local PrevDist = if PlaneKind == 1 then (PrevZ - Param)
		elseif PlaneKind == 2 then (Param - PrevZ)
		elseif PlaneKind == 3 then (PrevX + PrevZ * Param)
		elseif PlaneKind == 4 then (PrevZ * Param - PrevX)
		elseif PlaneKind == 5 then (PrevY + PrevZ * Param)
		else (PrevZ * Param - PrevY) :: number

	for i = 0, InputCount - 1 do
		const ReadOff = i * 24 :: number
		const CurX = buffer.readf32(Input, ReadOff) :: number
		const CurY = buffer.readf32(Input, ReadOff + 4) :: number
		const CurZ = buffer.readf32(Input, ReadOff + 8) :: number
		const CurU = buffer.readf32(Input, ReadOff + 12) :: number
		const CurV = buffer.readf32(Input, ReadOff + 16) :: number
		const CurDist = if PlaneKind == 1 then (CurZ - Param)
			elseif PlaneKind == 2 then (Param - CurZ)
			elseif PlaneKind == 3 then (CurX + CurZ * Param)
			elseif PlaneKind == 4 then (CurZ * Param - CurX)
			elseif PlaneKind == 5 then (CurY + CurZ * Param)
			else (CurZ * Param - CurY) :: number
		const PrevIn = PrevDist >= 0 :: boolean
		const CurIn = CurDist >= 0 :: boolean

		if PrevIn ~= CurIn then
			const T = PrevDist / (PrevDist - CurDist) :: number
			const WriteOff = OutputCount * 24 :: number
			buffer.writef32(Output, WriteOff, PrevX + (CurX - PrevX) * T)
			buffer.writef32(Output, WriteOff + 4, PrevY + (CurY - PrevY) * T)
			buffer.writef32(Output, WriteOff + 8, PrevZ + (CurZ - PrevZ) * T)
			buffer.writef32(Output, WriteOff + 12, PrevU + (CurU - PrevU) * T)
			buffer.writef32(Output, WriteOff + 16, PrevV + (CurV - PrevV) * T)
			OutputCount += 1
		end
		if CurIn then
			const WriteOff = OutputCount * 24 :: number
			buffer.writef32(Output, WriteOff, CurX)
			buffer.writef32(Output, WriteOff + 4, CurY)
			buffer.writef32(Output, WriteOff + 8, CurZ)
			buffer.writef32(Output, WriteOff + 12, CurU)
			buffer.writef32(Output, WriteOff + 16, CurV)
			OutputCount += 1
		end
		PrevX, PrevY, PrevZ, PrevU, PrevV, PrevDist = CurX, CurY, CurZ, CurU, CurV, CurDist
	end
	return OutputCount
end

-- Functions --
-- ============================================================================
-- 1. CAMERA-SPACE OBB TRANSFORM, PROJECTION & OUTCODE POLYGON CLIPPING
-- ============================================================================

--[=[
	Transforms an arbitrary shape's unit local vertices into camera space, computes local camera/sun vectors,
	and returns AllInside = true when the entire OBB lies strictly inside Near/Far and GuardBandX/Y.
	@param PositionBuffer buffer -- ECS Position buffer.
	@param DirectionsBuffer buffer -- ECS Directions buffer.
	@param SizeBuffer buffer -- ECS Size buffer.
	@param ComponentOffset number -- Byte offset into PositionBuffer and SizeBuffer.
	@param DirectionOffset number -- Byte offset into DirectionsBuffer.
	@param LocalVertices { vector } -- Unit shape local vertex positions.
	@param VertexCount number -- Number of vertices to transform.
	@param CameraVertices buffer -- Output camera-space vertex buffer (`12B` stride).
	@param CamPos vector -- Camera world position.
	@param CamRight vector -- Camera unit right basis vector.
	@param CamUp vector -- Camera unit up basis vector.
	@param CamLook vector -- Camera unit forward basis vector.
	@param SunVec vector -- Normalized sun light direction vector.
	@param GuardBandX number? -- Optional horizontal frustum guardband slope.
	@param GuardBandY number? -- Optional vertical frustum guardband slope.
	@param ProjOutBuf buffer? -- Optional fused screen-space output buffer when AllInside is true.
	@param FocalLength number? -- Optional camera focal length in pixels.
	@param HalfW number? -- Optional half viewport width in pixels.
	@param HalfH number? -- Optional half viewport height in pixels.
	@return (boolean, vector, vector, vector, boolean) -- (IsVisible, LocalCameraPos, HalfSize, LocalSun, AllInside).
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
	const PartPosition = vector.create(
		buffer.readf32(PositionBuffer, ComponentOffset),
		buffer.readf32(PositionBuffer, ComponentOffset + 4),
		buffer.readf32(PositionBuffer, ComponentOffset + 8)
	)
	const HalfSize = vector.create(
		buffer.readf32(SizeBuffer, ComponentOffset) * 0.5,
		buffer.readf32(SizeBuffer, ComponentOffset + 4) * 0.5,
		buffer.readf32(SizeBuffer, ComponentOffset + 8) * 0.5
	)
	const RelativePosition = PartPosition - CamPos
	const CameraSpaceCenterZ = vector.dot(RelativePosition, CamLook) :: number

	const LookAxis = vector.create(
		buffer.readf32(DirectionsBuffer, DirectionOffset),
		buffer.readf32(DirectionsBuffer, DirectionOffset + 4),
		buffer.readf32(DirectionsBuffer, DirectionOffset + 8)
	)
	const UpAxis = vector.create(
		buffer.readf32(DirectionsBuffer, DirectionOffset + 12),
		buffer.readf32(DirectionsBuffer, DirectionOffset + 16),
		buffer.readf32(DirectionsBuffer, DirectionOffset + 20)
	)
	const RightAxis = vector.create(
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
	const CameraSpaceRightAxis = vector.create(vector.dot(WorldRightAxis, CamRight), vector.dot(WorldRightAxis, CamUp), RightAxisCameraZ)
	const CameraSpaceUpAxis = vector.create(vector.dot(WorldUpAxis, CamRight), vector.dot(WorldUpAxis, CamUp), UpAxisCameraZ)
	const CameraSpaceLookAxis = vector.create(vector.dot(WorldLookAxis, CamRight), vector.dot(WorldLookAxis, CamUp), LookAxisCameraZ)

	local AllInside = false :: boolean
	if GuardBandX and GuardBandY then
		const ClampedMaxDepth = math.max(MaxDepthZ, NEAR_CLIP) :: number
		const ExtentX = math.abs(CameraSpaceRightAxis.x) + math.abs(CameraSpaceUpAxis.x) + math.abs(CameraSpaceLookAxis.x) :: number
		const HalfFrustumX = ClampedMaxDepth * GuardBandX :: number
		if CenterX + ExtentX < -HalfFrustumX or CenterX - ExtentX > HalfFrustumX then
			return false, vector.zero, vector.zero, vector.zero, false
		end

		const ExtentY = math.abs(CameraSpaceRightAxis.y) + math.abs(CameraSpaceUpAxis.y) + math.abs(CameraSpaceLookAxis.y) :: number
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

--[=[
	Calculates the camera focal length and frustum guardband scaling parameters.
	@param FovY number -- Vertical field of view in degrees.
	@param WIDTH number -- Viewport width in pixels.
	@param HEIGHT number -- Viewport height in pixels.
	@return (number, number, number) -- FocalLength, GuardBandX, GuardBandY.
]=]
function RenderMath.GetProjectionParameters(FovY: number, WIDTH: number, HEIGHT: number): (number, number, number)
	const FocalLength = (HEIGHT * 0.5) / math.tan(math.rad(FovY) * 0.5) :: number
	const GuardBandX = (WIDTH * 0.5 * GUARD_BAND_SCALE) / FocalLength :: number
	const GuardBandY = (HEIGHT * 0.5 * GUARD_BAND_SCALE) / FocalLength :: number
	return FocalLength, GuardBandX, GuardBandY
end

--[=[
	Clips a camera-space quad or triangle face against the 6 frustum planes using 6-bit outcodes
	and projects the surviving polygon into `Scratch.ProjectedVertices`.
	@param Scratch ClipScratch -- Pre-allocated camera-space & clipping buffers.
	@param Cam CameraFrame -- Cached camera projection & guardband plane state.
	@param V0Off number -- Byte offset of vertex 0 in `Scratch.ScreenVertices`.
	@param V1Off number -- Byte offset of vertex 1.
	@param V2Off number -- Byte offset of vertex 2.
	@param V3Off number -- Byte offset of vertex 3 (`-1` for triangles).
	@param ScaleU number -- Horizontal texture tile scale.
	@param ScaleV number -- Vertical texture tile scale.
	@param SkipUV boolean? -- When true, omits UV clipping and interpolation for untextured faces.
	@return number -- Total projected vertex count (`0` if trivially rejected/clipped out).
]=]
function RenderMath.ClipAndProjectFace(
	Scratch: ClipScratch,
	Cam: CameraFrame,
	V0Off: number, V1Off: number, V2Off: number, V3Off: number,
	ScaleU: number, ScaleV: number,
	SkipUV: boolean?
): number
	const CamVerts = Scratch.ScreenVertices
	const ProjVerts = Scratch.ProjectedVertices
	const ClipA = Scratch.ClipBufferA
	const ClipB = Scratch.ClipBufferB
	const Focal = Cam.FocalLength
	const GuardX, GuardY = Cam.GuardBandX, Cam.GuardBandY
	const HalfW, HalfH = Cam.HalfWidth, Cam.HalfHeight
	const IsQuad = (V3Off >= 0) :: boolean
	const NoUV = (SkipUV == true) :: boolean

	const X0, Y0, Z0 = buffer.readf32(CamVerts, V0Off), buffer.readf32(CamVerts, V0Off + 4), buffer.readf32(CamVerts, V0Off + 8)
	const X1, Y1, Z1 = buffer.readf32(CamVerts, V1Off), buffer.readf32(CamVerts, V1Off + 4), buffer.readf32(CamVerts, V1Off + 8)
	const X2, Y2, Z2 = buffer.readf32(CamVerts, V2Off), buffer.readf32(CamVerts, V2Off + 4), buffer.readf32(CamVerts, V2Off + 8)

	const C0 = computeOutcode(X0, Y0, Z0, GuardX, GuardY)
	const C1 = computeOutcode(X1, Y1, Z1, GuardX, GuardY)
	const C2 = computeOutcode(X2, Y2, Z2, GuardX, GuardY)

	local AndMask = bit32.band(C0, C1, C2) :: number
	local UnionMask = bit32.bor(C0, C1, C2) :: number
	local X3, Y3, Z3 = 0, 0, 0
	if IsQuad then
		X3, Y3, Z3 = buffer.readf32(CamVerts, V3Off), buffer.readf32(CamVerts, V3Off + 4), buffer.readf32(CamVerts, V3Off + 8)
		const C3 = computeOutcode(X3, Y3, Z3, GuardX, GuardY)
		AndMask = bit32.band(AndMask, C3)
		UnionMask = bit32.bor(UnionMask, C3)
	end
	if AndMask ~= 0 then
		return 0
	end

	if NoUV then
		if UnionMask == 0 then
			writeProjectedPosOnly(ProjVerts, 0, X0, Y0, 1 / Z0, Focal, HalfW, HalfH)
			writeProjectedPosOnly(ProjVerts, 24, X1, Y1, 1 / Z1, Focal, HalfW, HalfH)
			writeProjectedPosOnly(ProjVerts, 48, X2, Y2, 1 / Z2, Focal, HalfW, HalfH)
			if IsQuad then
				writeProjectedPosOnly(ProjVerts, 72, X3, Y3, 1 / Z3, Focal, HalfW, HalfH)
				return 4
			end
			return 3
		end

		buffer.writef32(ClipA, 0, X0); buffer.writef32(ClipA, 4, Y0); buffer.writef32(ClipA, 8, Z0)
		buffer.writef32(ClipA, 12, X1); buffer.writef32(ClipA, 16, Y1); buffer.writef32(ClipA, 20, Z1)
		buffer.writef32(ClipA, 24, X2); buffer.writef32(ClipA, 28, Y2); buffer.writef32(ClipA, 32, Z2)
		local Count = 3 :: number
		if IsQuad then
			buffer.writef32(ClipA, 36, X3); buffer.writef32(ClipA, 40, Y3); buffer.writef32(ClipA, 44, Z3)
			Count = 4
		end

		local Src, Dst = ClipA, ClipB
		if bit32.btest(UnionMask, 1) then
			Count = clipPlaneXYZ(Src, Count, Dst, 1, NEAR_CLIP)
			if Count < 3 then return 0 end
			Src, Dst = Dst, Src
		end
		if bit32.btest(UnionMask, 2) then
			Count = clipPlaneXYZ(Src, Count, Dst, 2, FAR_CLIP)
			if Count < 3 then return 0 end
			Src, Dst = Dst, Src
		end
		if bit32.btest(UnionMask, 4) then
			Count = clipPlaneXYZ(Src, Count, Dst, 3, GuardX)
			if Count < 3 then return 0 end
			Src, Dst = Dst, Src
		end
		if bit32.btest(UnionMask, 8) then
			Count = clipPlaneXYZ(Src, Count, Dst, 4, GuardX)
			if Count < 3 then return 0 end
			Src, Dst = Dst, Src
		end
		if bit32.btest(UnionMask, 16) then
			Count = clipPlaneXYZ(Src, Count, Dst, 5, GuardY)
			if Count < 3 then return 0 end
			Src, Dst = Dst, Src
		end
		if bit32.btest(UnionMask, 32) then
			Count = clipPlaneXYZ(Src, Count, Dst, 6, GuardY)
			if Count < 3 then return 0 end
			Src, Dst = Dst, Src
		end

		for i = 0, Count - 1 do
			const SOff = i * 12 :: number
			writeProjectedPosOnly(
				ProjVerts, i * 24,
				buffer.readf32(Src, SOff), buffer.readf32(Src, SOff + 4), 1 / buffer.readf32(Src, SOff + 8),
				Focal, HalfW, HalfH
			)
		end
		return Count
	end

	const U2, V2 = ScaleU, if IsQuad then 0 else ScaleV
	if UnionMask == 0 then
		writeProjectedVertex(ProjVerts, 0, X0, Y0, 1 / Z0, 0, ScaleV, Focal, HalfW, HalfH)
		writeProjectedVertex(ProjVerts, 24, X1, Y1, 1 / Z1, 0, 0, Focal, HalfW, HalfH)
		writeProjectedVertex(ProjVerts, 48, X2, Y2, 1 / Z2, U2, V2, Focal, HalfW, HalfH)
		if IsQuad then
			writeProjectedVertex(ProjVerts, 72, X3, Y3, 1 / Z3, ScaleU, ScaleV, Focal, HalfW, HalfH)
			return 4
		end
		return 3
	end

	buffer.writef32(ClipA, 0, X0); buffer.writef32(ClipA, 4, Y0); buffer.writef32(ClipA, 8, Z0); buffer.writef32(ClipA, 12, 0); buffer.writef32(ClipA, 16, ScaleV)
	buffer.writef32(ClipA, 24, X1); buffer.writef32(ClipA, 28, Y1); buffer.writef32(ClipA, 32, Z1); buffer.writef32(ClipA, 36, 0); buffer.writef32(ClipA, 40, 0)
	buffer.writef32(ClipA, 48, X2); buffer.writef32(ClipA, 52, Y2); buffer.writef32(ClipA, 56, Z2); buffer.writef32(ClipA, 60, U2); buffer.writef32(ClipA, 64, V2)
	local Count = 3 :: number
	if IsQuad then
		buffer.writef32(ClipA, 72, X3); buffer.writef32(ClipA, 76, Y3); buffer.writef32(ClipA, 80, Z3); buffer.writef32(ClipA, 84, ScaleU); buffer.writef32(ClipA, 88, ScaleV)
		Count = 4
	end

	local Src = ClipA :: buffer
	local Dst = ClipB :: buffer

	if bit32.btest(UnionMask, 1) then
		Count = clipPlaneXYZUV(Src, Count, Dst, 1, NEAR_CLIP)
		if Count < 3 then return 0 end
		Src, Dst = Dst, Src
	end
	if bit32.btest(UnionMask, 2) then
		Count = clipPlaneXYZUV(Src, Count, Dst, 2, FAR_CLIP)
		if Count < 3 then return 0 end
		Src, Dst = Dst, Src
	end
	if bit32.btest(UnionMask, 4) then
		Count = clipPlaneXYZUV(Src, Count, Dst, 3, GuardX)
		if Count < 3 then return 0 end
		Src, Dst = Dst, Src
	end
	if bit32.btest(UnionMask, 8) then
		Count = clipPlaneXYZUV(Src, Count, Dst, 4, GuardX)
		if Count < 3 then return 0 end
		Src, Dst = Dst, Src
	end
	if bit32.btest(UnionMask, 16) then
		Count = clipPlaneXYZUV(Src, Count, Dst, 5, GuardY)
		if Count < 3 then return 0 end
		Src, Dst = Dst, Src
	end
	if bit32.btest(UnionMask, 32) then
		Count = clipPlaneXYZUV(Src, Count, Dst, 6, GuardY)
		if Count < 3 then return 0 end
		Src, Dst = Dst, Src
	end

	for i = 0, Count - 1 do
		const Off = i * 24 :: number
		writeProjectedVertex(
			ProjVerts, Off,
			buffer.readf32(Src, Off), buffer.readf32(Src, Off + 4), 1 / buffer.readf32(Src, Off + 8),
			buffer.readf32(Src, Off + 12), buffer.readf32(Src, Off + 16),
			Focal, HalfW, HalfH
		)
	end
	return Count
end

--[=[
	Iterates and rasterizes a legacy packed batch of triangles (used by WorkerPartition/RenderTexture specs).
	@param RenderBuffer buffer -- Packed textured triangle batch buffer (`64B` stride).
	@param ByteCount number -- Total valid bytes in RenderBuffer.
	@param TextureBuffers { [number]: buffer } -- Map of TextureId to RGBA texel buffers.
	@param TextureWidth number -- Texture width in texels.
	@param TextureHeight number -- Texture height in texels.
	@param WIDTH number -- Target viewport width in pixels.
	@param HEIGHT number -- Target viewport height in pixels.
	@param PixelBuffer buffer -- Target RGBA pixel buffer.
	@param ZBuffer buffer -- Target F32 inverse-depth Z-buffer.
	@param BandStartY number? -- Optional inclusive starting scanline Y clamp.
	@param BandEndY number? -- Optional inclusive ending scanline Y clamp.
	@return (number, number) -- Modified scanline row range (DirtyMinY, DirtyMaxY).
]=]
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
	local DirtyMinY = HEIGHT :: number
	local DirtyMaxY = -1 :: number
	local ReadOffset = 0 :: number

	while ReadOffset < ByteCount do
		const TextureId = buffer.readu32(RenderBuffer, ReadOffset + 52) :: number
		const TriangleTextureBuffer: buffer? = if TextureId > 0 then TextureBuffers[TextureId] else nil

		local TriangleMinY: number, TriangleMaxY: number
		if TriangleTextureBuffer then
			TriangleMinY, TriangleMaxY = RasterizeSpan(
				buffer.readi16(RenderBuffer, ReadOffset), buffer.readi16(RenderBuffer, ReadOffset + 2),
				buffer.readf32(RenderBuffer, ReadOffset + 4), buffer.readf32(RenderBuffer, ReadOffset + 8), buffer.readf32(RenderBuffer, ReadOffset + 12),
				buffer.readi16(RenderBuffer, ReadOffset + 16), buffer.readi16(RenderBuffer, ReadOffset + 18),
				buffer.readf32(RenderBuffer, ReadOffset + 20), buffer.readf32(RenderBuffer, ReadOffset + 24), buffer.readf32(RenderBuffer, ReadOffset + 28),
				buffer.readi16(RenderBuffer, ReadOffset + 32), buffer.readi16(RenderBuffer, ReadOffset + 34),
				buffer.readf32(RenderBuffer, ReadOffset + 36), buffer.readf32(RenderBuffer, ReadOffset + 40), buffer.readf32(RenderBuffer, ReadOffset + 44),
				buffer.readu32(RenderBuffer, ReadOffset + 48),
				TriangleTextureBuffer, TextureWidth, TextureHeight,
				WIDTH, HEIGHT, RowStride, PixelBuffer, ZBuffer, BandStartY, BandEndY
			)
		else
			TriangleMinY, TriangleMaxY = RasterizeSpan(
				buffer.readi16(RenderBuffer, ReadOffset), buffer.readi16(RenderBuffer, ReadOffset + 2),
				buffer.readf32(RenderBuffer, ReadOffset + 4), 0, 0,
				buffer.readi16(RenderBuffer, ReadOffset + 16), buffer.readi16(RenderBuffer, ReadOffset + 18),
				buffer.readf32(RenderBuffer, ReadOffset + 20), 0, 0,
				buffer.readi16(RenderBuffer, ReadOffset + 32), buffer.readi16(RenderBuffer, ReadOffset + 34),
				buffer.readf32(RenderBuffer, ReadOffset + 36), 0, 0,
				buffer.readu32(RenderBuffer, ReadOffset + 48),
				nil, TextureWidth, TextureHeight,
				WIDTH, HEIGHT, RowStride, PixelBuffer, ZBuffer, BandStartY, BandEndY
			)
		end

		if TriangleMinY < DirtyMinY then DirtyMinY = TriangleMinY end
		if TriangleMaxY > DirtyMaxY then DirtyMaxY = TriangleMaxY end
		ReadOffset += BUFFER_LAYOUT_SIZE
	end

	return DirtyMinY, DirtyMaxY
end

return RenderMath
