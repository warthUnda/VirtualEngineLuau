--!strict
--!native
--!optimize 2

--[=[
	@class RenderEntityStageHelper
	Unified dual-stream (32B untextured / 64B textured) geometry staging module:
	camera/guardband plane caching, Cube 14-op fast path, OBB AllInside single projection,
	face backface culling, Lambertian lighting, 6-plane clipping, and quad/triangle emission.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const ConfigsFolder = SharedFolder:WaitForChild("Configs")
const RenderRoot = SharedFolder:WaitForChild("Systems"):WaitForChild("Render")

-- Libraries --
const RenderConfig = require(ConfigsFolder:WaitForChild("RenderConfig"))
const EcsConfigs = require(ConfigsFolder:WaitForChild("EcsConfigs"))
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const SettingsComponent = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Ecs"))
const VerticeFile = require(RenderRoot:WaitForChild("Core"):WaitForChild("VerticeFile"))
const RenderMath = require(RenderRoot:WaitForChild("Core"):WaitForChild("RenderMath"))
const Night = require(ConfigsFolder:WaitForChild("Night"))

-- Configs --
const AMBIENT_LIGHT = RenderConfig.AmbientLight :: number
const DIFFUSE_LIGHT = 1 - AMBIENT_LIGHT :: number
const INV_DIFFUSE_LIGHT = 1 / math.max(DIFFUSE_LIGHT, 1e-4) :: number
const NEAR_CLIP = RenderConfig.RenderNearClip :: number
const FAR_CLIP = RenderConfig.RenderFarClip :: number
const ECS_COMPONENT_STRIDE = EcsConfigs.PositionStride :: number
const ECS_DIRECTION_STRIDE = EcsConfigs.DirectionStride :: number
const ECS_VISUAL_STRIDE = EcsConfigs.VisualStride :: number
const ECS_PROPERTIES_STRIDE = EcsConfigs.SettingsStride :: number
const TEXTURE_STUDS_PER_TILE = RenderConfig.TextureStudsPerTile :: number
const INV_TEXTURE_STUDS_PER_TILE = if TEXTURE_STUDS_PER_TILE > 0 then 1 / TEXTURE_STUDS_PER_TILE else 0 :: number
const RENDER_MASK = SettingsComponent.RenderMask :: number
const SHAPE_ID_BIT_OFFSET = 3 :: number
const MAX_SHAPE_ID = SettingsComponent.MaxShapeId :: number
const MIN_TRIANGLE_AREA = RenderConfig.MinTriangleArea :: number
const UNTEXTURED_STRIDE = (RenderConfig.UntexturedBufferLayoutSize or 32) :: number
const TEXTURED_STRIDE = (RenderConfig.RenderBufferLayoutSize or 64) :: number
const MAX_TEXTURE_TILE_REPEAT = (RenderConfig.MaxTextureTileRepeat or 8) :: number
const UNTEX_SPAN_WEIGHT = (RenderConfig.UntexturedRowSpanWeight or 1) :: number
const UNTEX_BASE_COST = (RenderConfig.UntexturedRowBaseCost or 28) :: number
const TEX_SPAN_WEIGHT = (RenderConfig.TexturedRowSpanWeight or 2) :: number
const TEX_BASE_COST = (RenderConfig.TexturedRowBaseCost or 20) :: number

export type CameraFrame = RenderMath.CameraFrame

-- the camera frame plus this frame's lighting. Night.WriteLight fills the extra fields on the controller,
-- and since the whole frame table is what gets sent to the worker Actors, they light the same way.
type LitCameraFrame = CameraFrame & {
	SunVec: vector,
	AmbR: number, AmbG: number, AmbB: number,
	DirR: number, DirG: number, DirB: number,
}

export type EntitySlice = {
	Count: number,
	PosBuf: buffer,
	SizeBuf: buffer,
	DirBuf: buffer,
	VisBuf: buffer,
	PropBuf: buffer,
}

export type StageScratch = RenderMath.ClipScratch & {
	ProjectedShapeVerts: buffer,
}

export type StageOutput = {
	UntexTris: buffer,
	UntexBounds: buffer,
	UntexCount: number,
	MaxUntex: number,
	TexTris: buffer,
	TexBounds: buffer,
	TexCount: number,
	MaxTex: number,
	RowWorkDiff: buffer,
}

-- Buffers
const DefaultProjectedShapeVerts = buffer.create(VerticeFile.MaxShapeVertices * 12) :: buffer

-- Variables --
-- light for the frame being staged, set from the camera frame at the top of StageEntitySlice.
-- every VM (controller and each worker Actor) has its own copy of these. the starting values are the old day light.
local AmbR, AmbG, AmbB = AMBIENT_LIGHT, AMBIENT_LIGHT, AMBIENT_LIGHT
local DirR, DirG, DirB = DIFFUSE_LIGHT, DIFFUSE_LIGHT, DIFFUSE_LIGHT

-- Tables --
const DefaultEntitySlice: EntitySlice = {
	Count = 0,
	PosBuf = buffer.create(0),
	SizeBuf = buffer.create(0),
	DirBuf = buffer.create(0),
	VisBuf = buffer.create(0),
	PropBuf = buffer.create(0),
}

local RenderEntityStageHelper = {}

-- Local Functions --

-- Illumination is still the old scalar (AMBIENT + DIFFUSE * N.L) so none of the call sites changed,
-- N.L is recovered from it and the two light terms get their own colour per channel
local function packLitColor(R: number, G: number, B: number, Illumination: number): number
	const Ndl = math.max(0, (Illumination - AMBIENT_LIGHT) * INV_DIFFUSE_LIGHT) :: number
	return bit32.bor(
		math.floor(R * (AmbR + DirR * Ndl)),
		bit32.lshift(math.floor(G * (AmbG + DirG * Ndl)), 8),
		bit32.lshift(math.floor(B * (AmbB + DirB * Ndl)), 16),
		0xFF000000
	)
end

local function emitProjectedTriangle(
	Out: StageOutput,
	MaxW: number, MaxH: number,
	X0: number, Y0: number, IZ0: number, U0: number, V0: number,
	X1: number, Y1: number, IZ1: number, U1: number, V1: number,
	X2: number, Y2: number, IZ2: number, U2: number, V2: number,
	PackedColor: number, TextureId: number
)
	const Area = (X2 - X0) * (Y1 - Y0) - (Y2 - Y0) * (X1 - X0) :: number
	if Area <= MIN_TRIANGLE_AREA then
		return
	end
	const MinX = math.max(0, math.min(X0, X1, X2)) :: number
	const MaxX = math.min(MaxW, math.max(X0, X1, X2)) :: number
	const MinY = math.max(0, math.min(Y0, Y1, Y2)) :: number
	const MaxY = math.min(MaxH, math.max(Y0, Y1, Y2)) :: number
	if MinX > MaxX or MinY > MaxY then
		return
	end

	const InvA = 1 / Area :: number
	const SZ0, SZ1, SZ2 = IZ0 * InvA, IZ1 * InvA, IZ2 * InvA
	const HalfSpan = (MaxX - MinX + 1) * 0.5 :: number
	const RowWorkDiff = Out.RowWorkDiff

	if TextureId == 0 then
		if Out.UntexCount >= Out.MaxUntex then
			return
		end
		const Off = Out.UntexCount * UNTEXTURED_STRIDE :: number
		const Tris = Out.UntexTris
		buffer.writei16(Tris, Off, X0); buffer.writei16(Tris, Off + 2, Y0); buffer.writef32(Tris, Off + 4, SZ0)
		buffer.writei16(Tris, Off + 8, X1); buffer.writei16(Tris, Off + 10, Y1); buffer.writef32(Tris, Off + 12, SZ1)
		buffer.writei16(Tris, Off + 16, X2); buffer.writei16(Tris, Off + 18, Y2); buffer.writef32(Tris, Off + 20, SZ2)
		buffer.writeu32(Tris, Off + 24, PackedColor)
		const BOff = Out.UntexCount * 4 :: number
		buffer.writeu16(Out.UntexBounds, BOff, MinY); buffer.writeu16(Out.UntexBounds, BOff + 2, MaxY)
		const Cost = math.floor(HalfSpan * UNTEX_SPAN_WEIGHT + UNTEX_BASE_COST) :: number
		const SOff, EOff = MinY * 4, (MaxY + 1) * 4
		buffer.writei32(RowWorkDiff, SOff, buffer.readi32(RowWorkDiff, SOff) + Cost)
		buffer.writei32(RowWorkDiff, EOff, buffer.readi32(RowWorkDiff, EOff) - Cost)
		Out.UntexCount += 1
		return
	end

	if Out.TexCount >= Out.MaxTex then
		return
	end
	const Off = Out.TexCount * TEXTURED_STRIDE :: number
	const Tris = Out.TexTris
	buffer.writei16(Tris, Off, X0); buffer.writei16(Tris, Off + 2, Y0); buffer.writef32(Tris, Off + 4, SZ0); buffer.writef32(Tris, Off + 8, SZ0 * U0); buffer.writef32(Tris, Off + 12, SZ0 * V0)
	buffer.writei16(Tris, Off + 16, X1); buffer.writei16(Tris, Off + 18, Y1); buffer.writef32(Tris, Off + 20, SZ1); buffer.writef32(Tris, Off + 24, SZ1 * U1); buffer.writef32(Tris, Off + 28, SZ1 * V1)
	buffer.writei16(Tris, Off + 32, X2); buffer.writei16(Tris, Off + 34, Y2); buffer.writef32(Tris, Off + 36, SZ2); buffer.writef32(Tris, Off + 40, SZ2 * U2); buffer.writef32(Tris, Off + 44, SZ2 * V2)
	buffer.writeu32(Tris, Off + 48, PackedColor); buffer.writeu32(Tris, Off + 52, TextureId)
	const BOff = Out.TexCount * 4 :: number
	buffer.writeu16(Out.TexBounds, BOff, MinY); buffer.writeu16(Out.TexBounds, BOff + 2, MaxY)
	const Cost = math.floor(HalfSpan * TEX_SPAN_WEIGHT + TEX_BASE_COST) :: number
	const SOff, EOff = MinY * 4, (MaxY + 1) * 4
	buffer.writei32(RowWorkDiff, SOff, buffer.readi32(RowWorkDiff, SOff) + Cost)
	buffer.writei32(RowWorkDiff, EOff, buffer.readi32(RowWorkDiff, EOff) - Cost)
	Out.TexCount += 1
end

local function emitProjectedQuad(
	Out: StageOutput,
	MaxW: number, MaxH: number,
	X0: number, Y0: number, IZ0: number,
	X1: number, Y1: number, IZ1: number,
	X2: number, Y2: number, IZ2: number,
	X3: number, Y3: number, IZ3: number,
	ScaleU: number, ScaleV: number,
	PackedColor: number, TextureId: number
)
	emitProjectedTriangle(
		Out, MaxW, MaxH,
		X0, Y0, IZ0, 0, ScaleV,
		X1, Y1, IZ1, 0, 0,
		X2, Y2, IZ2, ScaleU, 0,
		PackedColor, TextureId
	)
	emitProjectedTriangle(
		Out, MaxW, MaxH,
		X0, Y0, IZ0, 0, ScaleV,
		X2, Y2, IZ2, ScaleU, 0,
		X3, Y3, IZ3, ScaleU, ScaleV,
		PackedColor, TextureId
	)
end

local function submitClippedFace(
	Scratch: StageScratch,
	Cam: CameraFrame,
	Out: StageOutput,
	V0Off: number, V1Off: number, V2Off: number, V3Off: number,
	ScaleU: number, ScaleV: number,
	PackedColor: number, TextureId: number
)
	if TextureId == 0 and Out.UntexCount >= Out.MaxUntex then return end
	if TextureId > 0 and Out.TexCount >= Out.MaxTex then return end

	const PolyVertCount = RenderMath.ClipAndProjectFace(Scratch, Cam, V0Off, V1Off, V2Off, V3Off, ScaleU, ScaleV)
	if PolyVertCount < 3 then
		return
	end

	const Proj = Scratch.ProjectedVertices
	const MaxW, MaxH = Cam.Width - 1, Cam.Height - 1
	const V0X, V0Y, IZ0 = buffer.readf32(Proj, 0), buffer.readf32(Proj, 4), buffer.readf32(Proj, 8)
	const U0, V0 = buffer.readf32(Proj, 12), buffer.readf32(Proj, 16)

	for TriIdx = 2, PolyVertCount - 1 do
		const V1O, V2O = (TriIdx - 1) * 24, TriIdx * 24
		emitProjectedTriangle(
			Out, MaxW, MaxH,
			V0X, V0Y, IZ0, U0, V0,
			buffer.readf32(Proj, V1O), buffer.readf32(Proj, V1O + 4), buffer.readf32(Proj, V1O + 8), buffer.readf32(Proj, V1O + 12), buffer.readf32(Proj, V1O + 16),
			buffer.readf32(Proj, V2O), buffer.readf32(Proj, V2O + 4), buffer.readf32(Proj, V2O + 8), buffer.readf32(Proj, V2O + 12), buffer.readf32(Proj, V2O + 16),
			PackedColor, TextureId
		)
	end
end

local function stageCubeEntity(
	Slice: EntitySlice,
	CompOff: number, DirOff: number,
	PartR: number, PartG: number, PartB: number,
	TextureId: number, TileX: number, TileY: number, TileZ: number,
	Cam: CameraFrame,
	Scratch: StageScratch,
	Out: StageOutput
)
	const PosBuf, SizeBuf, DirBuf = Slice.PosBuf, Slice.SizeBuf, Slice.DirBuf
	const HX, HY, HZ = buffer.readf32(SizeBuf, CompOff) * 0.5, buffer.readf32(SizeBuf, CompOff + 4) * 0.5, buffer.readf32(SizeBuf, CompOff + 8) * 0.5
	if HX <= 0 or HY <= 0 or HZ <= 0 then
		return
	end
	const PartPos = vector.create(buffer.readf32(PosBuf, CompOff), buffer.readf32(PosBuf, CompOff + 4), buffer.readf32(PosBuf, CompOff + 8))
	const Rel = PartPos - Cam.Pos
	const CenterZ = vector.dot(Rel, Cam.Look) :: number

	-- VirtualEngine ComponentLibrary stores Right (0..11), Up (12..23), Look (24..35)
	const RightA = vector.create(buffer.readf32(DirBuf, DirOff), buffer.readf32(DirBuf, DirOff + 4), buffer.readf32(DirBuf, DirOff + 8))
	const UpA = vector.create(buffer.readf32(DirBuf, DirOff + 12), buffer.readf32(DirBuf, DirOff + 16), buffer.readf32(DirBuf, DirOff + 20))
	const LookA = vector.create(buffer.readf32(DirBuf, DirOff + 24), buffer.readf32(DirBuf, DirOff + 28), buffer.readf32(DirBuf, DirOff + 32))

	const WR, WU, WL = RightA * HX, UpA * HY, LookA * HZ
	const RZ, UZ, LZ = vector.dot(WR, Cam.Look), vector.dot(WU, Cam.Look), vector.dot(WL, Cam.Look)
	const ExtZ = math.abs(RZ) + math.abs(UZ) + math.abs(LZ) :: number
	const MaxZ, MinZ = CenterZ + ExtZ, CenterZ - ExtZ
	if MaxZ < NEAR_CLIP or MinZ > FAR_CLIP then
		return
	end

	const CenterX, CenterY = vector.dot(Rel, Cam.Right), vector.dot(Rel, Cam.Up)
	const CamR = vector.create(vector.dot(WR, Cam.Right), vector.dot(WR, Cam.Up), RZ)
	const CamU = vector.create(vector.dot(WU, Cam.Right), vector.dot(WU, Cam.Up), UZ)
	const CamL = vector.create(vector.dot(WL, Cam.Right), vector.dot(WL, Cam.Up), LZ)

	const ClampedMaxZ = math.max(MaxZ, NEAR_CLIP) :: number
	const ExtX = math.abs(CamR.x) + math.abs(CamU.x) + math.abs(CamL.x) :: number
	const HalfFX = ClampedMaxZ * Cam.GuardBandX :: number
	if CenterX + ExtX < -HalfFX or CenterX - ExtX > HalfFX then
		return
	end
	const ExtY = math.abs(CamR.y) + math.abs(CamU.y) + math.abs(CamL.y) :: number
	const HalfFY = ClampedMaxZ * Cam.GuardBandY :: number
	if CenterY + ExtY < -HalfFY or CenterY - ExtY > HalfFY then
		return
	end

	-- 14-op add/sub vector tree for all 8 corners
	const CamC = vector.create(CenterX, CenterY, CenterZ)
	const CM, CP = CamC - CamR, CamC + CamR
	const CMM, CMP, CPM, CPP = CM - CamU, CM + CamU, CP - CamU, CP + CamU
	const V1, V2, V3, V4 = CMM + CamL, CPM + CamL, CPP + CamL, CMP + CamL
	const V5, V6, V7, V8 = CMM - CamL, CPM - CamL, CPP - CamL, CMP - CamL

	const LCamX, LCamY, LCamZ = -vector.dot(Rel, RightA), -vector.dot(Rel, UpA), -vector.dot(Rel, LookA)
	const SunVec = (Cam :: LitCameraFrame).SunVec
	const SunX, SunY, SunZ = vector.dot(RightA, SunVec), vector.dot(UpA, SunVec), vector.dot(LookA, SunVec)
	const AllInside = (
		MinZ >= NEAR_CLIP and MaxZ <= FAR_CLIP
		and (math.abs(CenterX) + ExtX) <= MinZ * Cam.GuardBandX
		and (math.abs(CenterY) + ExtY) <= MinZ * Cam.GuardBandY
	) :: boolean

	if AllInside then
		const Focal, HalfW, HalfH = Cam.FocalLength, Cam.HalfWidth, Cam.HalfHeight
		const MaxW, MaxH = Cam.Width - 1, Cam.Height - 1
		const IZ1 = 1 / V1.z; const S1 = IZ1 * Focal; const X1, Y1 = math.floor(V1.x * S1 + HalfW), math.floor(-V1.y * S1 + HalfH)
		const IZ2 = 1 / V2.z; const S2 = IZ2 * Focal; const X2, Y2 = math.floor(V2.x * S2 + HalfW), math.floor(-V2.y * S2 + HalfH)
		const IZ3 = 1 / V3.z; const S3 = IZ3 * Focal; const X3, Y3 = math.floor(V3.x * S3 + HalfW), math.floor(-V3.y * S3 + HalfH)
		const IZ4 = 1 / V4.z; const S4 = IZ4 * Focal; const X4, Y4 = math.floor(V4.x * S4 + HalfW), math.floor(-V4.y * S4 + HalfH)
		const IZ5 = 1 / V5.z; const S5 = IZ5 * Focal; const X5, Y5 = math.floor(V5.x * S5 + HalfW), math.floor(-V5.y * S5 + HalfH)
		const IZ6 = 1 / V6.z; const S6 = IZ6 * Focal; const X6, Y6 = math.floor(V6.x * S6 + HalfW), math.floor(-V6.y * S6 + HalfH)
		const IZ7 = 1 / V7.z; const S7 = IZ7 * Focal; const X7, Y7 = math.floor(V7.x * S7 + HalfW), math.floor(-V7.y * S7 + HalfH)
		const IZ8 = 1 / V8.z; const S8 = IZ8 * Focal; const X8, Y8 = math.floor(V8.x * S8 + HalfW), math.floor(-V8.y * S8 + HalfH)

		if LCamZ > HZ - 1e-3 then
			const Col = packLitColor(PartR, PartG, PartB, AMBIENT_LIGHT + DIFFUSE_LIGHT * math.max(0, SunZ))
			emitProjectedQuad(Out, MaxW, MaxH, X1, Y1, IZ1, X4, Y4, IZ4, X3, Y3, IZ3, X2, Y2, IZ2, TileX, TileY, Col, TextureId)
		elseif LCamZ < -HZ + 1e-3 then
			const Col = packLitColor(PartR, PartG, PartB, AMBIENT_LIGHT + DIFFUSE_LIGHT * math.max(0, -SunZ))
			emitProjectedQuad(Out, MaxW, MaxH, X5, Y5, IZ5, X6, Y6, IZ6, X7, Y7, IZ7, X8, Y8, IZ8, TileX, TileY, Col, TextureId)
		end
		if LCamY > HY - 1e-3 then
			const Col = packLitColor(PartR, PartG, PartB, AMBIENT_LIGHT + DIFFUSE_LIGHT * math.max(0, SunY))
			emitProjectedQuad(Out, MaxW, MaxH, X3, Y3, IZ3, X4, Y4, IZ4, X8, Y8, IZ8, X7, Y7, IZ7, TileX, TileZ, Col, TextureId)
		elseif LCamY < -HY + 1e-3 then
			const Col = packLitColor(PartR, PartG, PartB, AMBIENT_LIGHT + DIFFUSE_LIGHT * math.max(0, -SunY))
			emitProjectedQuad(Out, MaxW, MaxH, X1, Y1, IZ1, X2, Y2, IZ2, X6, Y6, IZ6, X5, Y5, IZ5, TileX, TileZ, Col, TextureId)
		end
		if LCamX > HX - 1e-3 then
			const Col = packLitColor(PartR, PartG, PartB, AMBIENT_LIGHT + DIFFUSE_LIGHT * math.max(0, SunX))
			emitProjectedQuad(Out, MaxW, MaxH, X2, Y2, IZ2, X3, Y3, IZ3, X7, Y7, IZ7, X6, Y6, IZ6, TileZ, TileY, Col, TextureId)
		elseif LCamX < -HX + 1e-3 then
			const Col = packLitColor(PartR, PartG, PartB, AMBIENT_LIGHT + DIFFUSE_LIGHT * math.max(0, -SunX))
			emitProjectedQuad(Out, MaxW, MaxH, X1, Y1, IZ1, X5, Y5, IZ5, X8, Y8, IZ8, X4, Y4, IZ4, TileZ, TileY, Col, TextureId)
		end
		return
	end

	const ScreenVerts = Scratch.ScreenVertices
	buffer.writef32(ScreenVerts, 0, V1.x); buffer.writef32(ScreenVerts, 4, V1.y); buffer.writef32(ScreenVerts, 8, V1.z)
	buffer.writef32(ScreenVerts, 12, V2.x); buffer.writef32(ScreenVerts, 16, V2.y); buffer.writef32(ScreenVerts, 20, V2.z)
	buffer.writef32(ScreenVerts, 24, V3.x); buffer.writef32(ScreenVerts, 28, V3.y); buffer.writef32(ScreenVerts, 32, V3.z)
	buffer.writef32(ScreenVerts, 36, V4.x); buffer.writef32(ScreenVerts, 40, V4.y); buffer.writef32(ScreenVerts, 44, V4.z)
	buffer.writef32(ScreenVerts, 48, V5.x); buffer.writef32(ScreenVerts, 52, V5.y); buffer.writef32(ScreenVerts, 56, V5.z)
	buffer.writef32(ScreenVerts, 60, V6.x); buffer.writef32(ScreenVerts, 64, V6.y); buffer.writef32(ScreenVerts, 68, V6.z)
	buffer.writef32(ScreenVerts, 72, V7.x); buffer.writef32(ScreenVerts, 76, V7.y); buffer.writef32(ScreenVerts, 80, V7.z)
	buffer.writef32(ScreenVerts, 84, V8.x); buffer.writef32(ScreenVerts, 88, V8.y); buffer.writef32(ScreenVerts, 92, V8.z)

	if LCamZ > HZ - 1e-3 then
		const Col = packLitColor(PartR, PartG, PartB, AMBIENT_LIGHT + DIFFUSE_LIGHT * math.max(0, SunZ))
		submitClippedFace(Scratch, Cam, Out, 0, 36, 24, 12, TileX, TileY, Col, TextureId)
	elseif LCamZ < -HZ + 1e-3 then
		const Col = packLitColor(PartR, PartG, PartB, AMBIENT_LIGHT + DIFFUSE_LIGHT * math.max(0, -SunZ))
		submitClippedFace(Scratch, Cam, Out, 48, 60, 72, 84, TileX, TileY, Col, TextureId)
	end
	if LCamY > HY - 1e-3 then
		const Col = packLitColor(PartR, PartG, PartB, AMBIENT_LIGHT + DIFFUSE_LIGHT * math.max(0, SunY))
		submitClippedFace(Scratch, Cam, Out, 24, 36, 84, 72, TileX, TileZ, Col, TextureId)
	elseif LCamY < -HY + 1e-3 then
		const Col = packLitColor(PartR, PartG, PartB, AMBIENT_LIGHT + DIFFUSE_LIGHT * math.max(0, -SunY))
		submitClippedFace(Scratch, Cam, Out, 0, 12, 60, 48, TileX, TileZ, Col, TextureId)
	end
	if LCamX > HX - 1e-3 then
		const Col = packLitColor(PartR, PartG, PartB, AMBIENT_LIGHT + DIFFUSE_LIGHT * math.max(0, SunX))
		submitClippedFace(Scratch, Cam, Out, 12, 24, 72, 60, TileZ, TileY, Col, TextureId)
	elseif LCamX < -HX + 1e-3 then
		const Col = packLitColor(PartR, PartG, PartB, AMBIENT_LIGHT + DIFFUSE_LIGHT * math.max(0, -SunX))
		submitClippedFace(Scratch, Cam, Out, 0, 48, 84, 36, TileZ, TileY, Col, TextureId)
	end
end

-- Functions --
-- ============================================================================
-- 1. CAMERA CACHE SYNC & DUAL-STREAM GEOMETRY STAGING
-- ============================================================================

--[=[
	Updates cached camera basis SIMD vectors, projection scalars, and precomputed guardband clip plane vectors.
	Also writes the time-of-day lighting into the frame (Night.WriteLight) so workers get it with the camera.
	@param RendererObj any -- Renderer state table holding CameraFrame and cached projection values.
	@param CamCF CFrame -- Current camera world CFrame.
	@param CamFOV number -- Vertical field of view in degrees.
	@param Width number -- Active frame width in pixels.
	@param Height number -- Active frame height in pixels.
]=]
function RenderEntityStageHelper.SyncCameraCache(
	RendererObj: any,
	CamCF: CFrame,
	CamFOV: number,
	Width: number,
	Height: number
)
	const Frame = RendererObj.CameraFrame :: CameraFrame
	if CamCF ~= RendererObj.CachedCameraCFrame then
		const Pos, Right, Up, Look = CamCF.Position, CamCF.RightVector, CamCF.UpVector, CamCF.LookVector
		RendererObj.CachedCameraCFrame = CamCF
		const PosVec = vector.create(Pos.X, Pos.Y, Pos.Z)
		const RightVec = vector.create(Right.X, Right.Y, Right.Z)
		const UpVec = vector.create(Up.X, Up.Y, Up.Z)
		const LookVec = vector.create(Look.X, Look.Y, Look.Z)
		RendererObj.CachedCameraPosVec = PosVec
		Frame.Pos, Frame.Right, Frame.Up, Frame.Look = PosVec, RightVec, UpVec, LookVec
	end

	if
		CamFOV ~= RendererObj.CachedCameraFOV
		or Width ~= RendererObj.CachedProjWidth
		or Height ~= RendererObj.CachedProjHeight
	then
		const Focal: number, GuardX: number, GuardY: number =
			RenderMath.GetProjectionParameters(CamFOV, Width, Height)
		RendererObj.CachedFocalLength = Focal
		RendererObj.CachedCameraFOV = CamFOV
		RendererObj.CachedProjWidth = Width
		RendererObj.CachedProjHeight = Height
		Frame.FocalLength = Focal
		Frame.GuardBandX, Frame.GuardBandY = GuardX, GuardY
		Frame.Width, Frame.Height = Width, Height
		Frame.HalfWidth, Frame.HalfHeight = Width * 0.5, Height * 0.5
		Frame.PlaneLeft = vector.create(1, 0, GuardX)
		Frame.PlaneRight = vector.create(-1, 0, GuardX)
		Frame.PlaneBottom = vector.create(0, 1, GuardY)
		Frame.PlaneTop = vector.create(0, -1, GuardY)
	end

	Night.WriteLight(Frame)
end

--[=[
	Transforms and stages a contiguous slice of entities `[0 .. Slice.Count - 1]` from raw ECS component
	buffers into dual 32-byte untextured and 64-byte textured triangle buffers.
	@param Slice EntitySlice -- Input ECS component slice buffers and count.
	@param Cam CameraFrame -- Cached camera basis and projection frustum planes (plus lighting from Night.WriteLight).
	@param Scratch StageScratch -- Pre-allocated per-worker vertex and clip scratch buffers.
	@param Out StageOutput -- Output dual-stream triangle buffers and row-work accumulator.
	@return (number, number) -- (UntexTriangleCount, TexTriangleCount).
]=]
function RenderEntityStageHelper.StageEntitySlice(
	Slice: EntitySlice,
	Cam: CameraFrame,
	Scratch: StageScratch,
	Out: StageOutput
): (number, number)
	Out.UntexCount = 0
	Out.TexCount = 0

	const EntityCount = Slice.Count
	if EntityCount <= 0 then
		return 0, 0
	end

	-- this frame's light, taken from the camera frame (works the same on the controller and in every worker)
	const Lit = Cam :: LitCameraFrame
	const SunVec = Lit.SunVec
	AmbR, AmbG, AmbB = Lit.AmbR, Lit.AmbG, Lit.AmbB
	DirR, DirG, DirB = Lit.DirR, Lit.DirG, Lit.DirB

	const PosBuf, SizeBuf, DirBuf = Slice.PosBuf, Slice.SizeBuf, Slice.DirBuf
	const VisBuf, PropBuf = Slice.VisBuf, Slice.PropBuf
	const ScreenVerts = Scratch.ScreenVertices
	const ProjShapeVerts = Scratch.ProjectedShapeVerts or DefaultProjectedShapeVerts
	const HalfW, HalfH = Cam.HalfWidth, Cam.HalfHeight
	const MaxW, MaxH = Cam.Width - 1, Cam.Height - 1
	const ShapeTable = VerticeFile.ShapeData
	const DefaultShape = ShapeTable[0]

	for idx = 0, EntityCount - 1 do
		const PropReg = buffer.readu32(PropBuf, idx * ECS_PROPERTIES_STRIDE) :: number
		if bit32.band(PropReg, RENDER_MASK) ~= RENDER_MASK then
			continue
		end

		const CompOff = idx * ECS_COMPONENT_STRIDE :: number
		const DirOff = idx * ECS_DIRECTION_STRIDE :: number
		const ShapeId = bit32.band(bit32.rshift(PropReg, SHAPE_ID_BIT_OFFSET), MAX_SHAPE_ID) :: number
		const TextureId = 0 :: number
		const VisOff = idx * ECS_VISUAL_STRIDE :: number
		const PartR = if TextureId == 0 then buffer.readu8(VisBuf, VisOff) else 255 :: number
		const PartG = if TextureId == 0 then buffer.readu8(VisBuf, VisOff + 1) else 255 :: number
		const PartB = if TextureId == 0 then buffer.readu8(VisBuf, VisOff + 2) else 255 :: number

		const HasTiling = TextureId > 0 and INV_TEXTURE_STUDS_PER_TILE > 0
		const TileX = if HasTiling then math.clamp(math.floor(buffer.readf32(SizeBuf, CompOff) * INV_TEXTURE_STUDS_PER_TILE + 0.5), 1, MAX_TEXTURE_TILE_REPEAT) else 1 :: number
		const TileY = if HasTiling then math.clamp(math.floor(buffer.readf32(SizeBuf, CompOff + 4) * INV_TEXTURE_STUDS_PER_TILE + 0.5), 1, MAX_TEXTURE_TILE_REPEAT) else 1 :: number
		const TileZ = if HasTiling then math.clamp(math.floor(buffer.readf32(SizeBuf, CompOff + 8) * INV_TEXTURE_STUDS_PER_TILE + 0.5), 1, MAX_TEXTURE_TILE_REPEAT) else 1 :: number

		if ShapeId == 0 then
			stageCubeEntity(Slice, CompOff, DirOff, PartR, PartG, PartB, TextureId, TileX, TileY, TileZ, Cam, Scratch, Out)
			continue
		end

		const ShapeMesh = ShapeTable[ShapeId] or DefaultShape
		const IsVisible, LocalCam, HalfSize, LocalSun, AllInside = RenderMath.TransformShapeCameraVertices(
			PosBuf, DirBuf, SizeBuf, CompOff, DirOff,
			ShapeMesh.LocalVertices, ShapeMesh.VertexCount, ScreenVerts,
			Cam.Pos, Cam.Right, Cam.Up, Cam.Look, SunVec, Cam.GuardBandX, Cam.GuardBandY
		)
		if not IsVisible then
			continue
		end

		if AllInside then
			for VIdx = 0, ShapeMesh.VertexCount - 1 do
				const VOff = VIdx * 12 :: number
				const IZ = 1 / buffer.readf32(ScreenVerts, VOff + 8) :: number
				const Sc = IZ * Cam.FocalLength :: number
				buffer.writef32(ProjShapeVerts, VOff, math.floor(buffer.readf32(ScreenVerts, VOff) * Sc + HalfW))
				buffer.writef32(ProjShapeVerts, VOff + 4, math.floor(-buffer.readf32(ScreenVerts, VOff + 4) * Sc + HalfH))
				buffer.writef32(ProjShapeVerts, VOff + 8, IZ)
			end
		end

		const IsUniform = ShapeMesh.IsAxisAligned or (math.abs(HalfSize.x - HalfSize.y) < 1e-4 and math.abs(HalfSize.y - HalfSize.z) < 1e-4)
		const InvHalfSize = if not IsUniform
			then vector.create(if HalfSize.x > 1e-4 then 1 / HalfSize.x else 1, if HalfSize.y > 1e-4 then 1 / HalfSize.y else 1, if HalfSize.z > 1e-4 then 1 / HalfSize.z else 1)
			else vector.zero
		const Faces = ShapeMesh.Faces

		for f = 1, #Faces do
			const Face = Faces[f]
			const TestNormal = if IsUniform then Face.Normal else Face.Normal * InvHalfSize
			if vector.dot(LocalCam - Face.PointOnFace * HalfSize, TestNormal) <= -1e-3 then
				continue
			end

			const UnitNormal = if IsUniform then Face.Normal else vector.normalize(TestNormal)
			const Illum = AMBIENT_LIGHT + DIFFUSE_LIGHT * math.max(0, vector.dot(UnitNormal, LocalSun)) :: number
			const PackedColor = packLitColor(PartR, PartG, PartB, Illum)
			const ScaleU = if Face.UAxisIndex == 1 then TileX elseif Face.UAxisIndex == 2 then TileY else TileZ :: number
			const ScaleV = if Face.VAxisIndex == 1 then TileX elseif Face.VAxisIndex == 2 then TileY else TileZ :: number

			-- the faces in VerticeFile are wound the opposite way from the cube fast path above.
			-- the rasterizer throws away triangles with the wrong winding, so without this every
			-- sphere, cylinder and wedge got culled and nothing showed up. swapping two vertices
			-- (quad: 2nd and 4th, triangle: 2nd and 3rd) turns each face around.
			local O0, O1, O2, O3 = Face.V0ByteOffset, Face.V1ByteOffset, Face.V2ByteOffset, Face.V3ByteOffset
			if O3 >= 0 then
				O1, O3 = O3, O1
			else
				O1, O2 = O2, O1
			end

			if AllInside then
				const X0, Y0, IZ0 = buffer.readf32(ProjShapeVerts, O0), buffer.readf32(ProjShapeVerts, O0 + 4), buffer.readf32(ProjShapeVerts, O0 + 8)
				const X1, Y1, IZ1 = buffer.readf32(ProjShapeVerts, O1), buffer.readf32(ProjShapeVerts, O1 + 4), buffer.readf32(ProjShapeVerts, O1 + 8)
				const X2, Y2, IZ2 = buffer.readf32(ProjShapeVerts, O2), buffer.readf32(ProjShapeVerts, O2 + 4), buffer.readf32(ProjShapeVerts, O2 + 8)
				if O3 >= 0 then
					const X3, Y3, IZ3 = buffer.readf32(ProjShapeVerts, O3), buffer.readf32(ProjShapeVerts, O3 + 4), buffer.readf32(ProjShapeVerts, O3 + 8)
					emitProjectedQuad(Out, MaxW, MaxH, X0, Y0, IZ0, X1, Y1, IZ1, X2, Y2, IZ2, X3, Y3, IZ3, ScaleU, ScaleV, PackedColor, TextureId)
				else
					emitProjectedTriangle(Out, MaxW, MaxH, X0, Y0, IZ0, 0, ScaleV, X1, Y1, IZ1, 0, 0, X2, Y2, IZ2, ScaleU, ScaleV, PackedColor, TextureId)
				end
			else
				submitClippedFace(Scratch, Cam, Out, O0, O1, O2, O3, ScaleU, ScaleV, PackedColor, TextureId)
			end
		end
	end

	return Out.UntexCount, Out.TexCount
end

--[=[
	Convenience wrapper staging all entities in an EcsStorageTable synchronously into dual 32B/64B buffers.
	@param Storage EcsTypes.EcsStorageTable -- Source ECS storage to stage.
	@param Cam CameraFrame -- Cached camera basis and projection frustum planes.
	@param Scratch StageScratch -- Pre-allocated vertex and clip scratch buffers.
	@param Out StageOutput -- Output dual-stream triangle buffers and row-work accumulator.
	@param EntityCountOverride number? -- Optional high-water entity count limit.
	@return (number, number) -- (UntexTriangleCount, TexTriangleCount).
]=]
function RenderEntityStageHelper.StageEntitiesDual(
	Storage: EcsTypes.EcsStorageTable,
	Cam: CameraFrame,
	Scratch: StageScratch,
	Out: StageOutput,
	EntityCountOverride: number?
): (number, number)
	const MaxSlots = buffer.len(Storage.Settings) // ECS_PROPERTIES_STRIDE :: number
	const EntityCount = if EntityCountOverride ~= nil
		then math.clamp(EntityCountOverride, 0, MaxSlots)
		else MaxSlots :: number
	if EntityCount <= 0 then
		Out.UntexCount = 0
		Out.TexCount = 0
		return 0, 0
	end
	DefaultEntitySlice.Count = EntityCount
	DefaultEntitySlice.PosBuf = Storage.Position
	DefaultEntitySlice.SizeBuf = Storage.Size
	DefaultEntitySlice.DirBuf = Storage.Direction
	DefaultEntitySlice.VisBuf = Storage.Visual
	DefaultEntitySlice.PropBuf = Storage.Settings
	return RenderEntityStageHelper.StageEntitySlice(DefaultEntitySlice, Cam, Scratch, Out)
end

-- Shadows uses these to draw its polygons through the normal path
RenderEntityStageHelper.SubmitClippedFace = submitClippedFace
RenderEntityStageHelper.PackLitColor = packLitColor

return RenderEntityStageHelper