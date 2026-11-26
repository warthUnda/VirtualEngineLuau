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
const RenderRoot = SharedFolder:WaitForChild("Utilities"):WaitForChild("Render")

-- Libraries --
const SystemsConfigs = require(SharedFolder:WaitForChild("SystemsConfigs"))
const ECSMain = require(SharedFolder:WaitForChild("ECSMain"))
const VerticeFile = require(RenderRoot:WaitForChild("Core"):WaitForChild("VerticeFile"))
const RenderMath = require(RenderRoot:WaitForChild("Core"):WaitForChild("RenderMath"))

-- Configs --
const SUN_DIRECTION = SystemsConfigs.SunDirection :: Vector3
const SUN_VEC = vector.create(SUN_DIRECTION.X, SUN_DIRECTION.Y, SUN_DIRECTION.Z)
const AMBIENT_LIGHT = SystemsConfigs.AmbientLight :: number
const DIFFUSE_LIGHT = 1 - AMBIENT_LIGHT :: number
const NEAR_CLIP = SystemsConfigs.RenderNearClip :: number
const FAR_CLIP = SystemsConfigs.RenderFarClip :: number
const ECS_COMPONENT_STRIDE = SystemsConfigs.ECSComponentStride :: number
const ECS_DIRECTION_STRIDE = SystemsConfigs.ECSDirectionStride :: number
const ECS_VISUAL_STRIDE = SystemsConfigs.ECSVisualStride :: number
const ECS_PROPERTIES_STRIDE = SystemsConfigs.ECSPropertiesStride :: number
const TEXTURE_STUDS_PER_TILE = SystemsConfigs.TextureStudsPerTile :: number
const INV_TEXTURE_STUDS_PER_TILE = if TEXTURE_STUDS_PER_TILE > 0 then 1 / TEXTURE_STUDS_PER_TILE else 0 :: number
const FLAG_IS_VISIBLE = bit32.lshift(1, 2) :: number
const MIN_TRIANGLE_AREA = SystemsConfigs.MinTriangleArea :: number
const UNTEXTURED_STRIDE = (SystemsConfigs.UntexturedBufferLayoutSize or 32) :: number
const TEXTURED_STRIDE = (SystemsConfigs.RenderBufferLayoutSize or 64) :: number
const MAX_TEXTURE_TILE_REPEAT = (SystemsConfigs.MaxTextureTileRepeat or 8) :: number
const UNTEX_SPAN_WEIGHT = (SystemsConfigs.UntexturedRowSpanWeight or 1) :: number
const UNTEX_BASE_COST = (SystemsConfigs.UntexturedRowBaseCost or 28) :: number
const TEX_SPAN_WEIGHT = (SystemsConfigs.TexturedRowSpanWeight or 2) :: number
const TEX_BASE_COST = (SystemsConfigs.TexturedRowBaseCost or 20) :: number

export type CameraFrame = RenderMath.CameraFrame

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

local function packLitColor(R: number, G: number, B: number, Illumination: number): number
	return bit32.bor(
		math.floor(R * Illumination),
		bit32.lshift(math.floor(G * Illumination), 8),
		bit32.lshift(math.floor(B * Illumination), 16),
		0xFF000000
	)
end

local function emitUntexTriangle(
	Out: StageOutput,
	MaxW: number, MaxH: number,
	X0: number, Y0: number, IZ0: number,
	X1: number, Y1: number, IZ1: number,
	X2: number, Y2: number, IZ2: number,
	PackedColor: number
)
	const Area = (X2 - X0) * (Y1 - Y0) - (Y2 - Y0) * (X1 - X0) :: number
	if Area <= MIN_TRIANGLE_AREA then return end
	const MinX = math.max(0, math.min(X0, X1, X2)) :: number
	const MaxX = math.min(MaxW, math.max(X0, X1, X2)) :: number
	const MinY = math.max(0, math.min(Y0, Y1, Y2)) :: number
	const MaxY = math.min(MaxH, math.max(Y0, Y1, Y2)) :: number
	if MinX > MaxX or MinY > MaxY then return end

	const Count = Out.UntexCount :: number
	if Count >= Out.MaxUntex then return end

	const InvA = 1 / Area :: number
	const Off = Count * UNTEXTURED_STRIDE :: number
	const Tris = Out.UntexTris
	buffer.writei16(Tris, Off, X0); buffer.writei16(Tris, Off + 2, Y0); buffer.writef32(Tris, Off + 4, IZ0 * InvA)
	buffer.writei16(Tris, Off + 8, X1); buffer.writei16(Tris, Off + 10, Y1); buffer.writef32(Tris, Off + 12, IZ1 * InvA)
	buffer.writei16(Tris, Off + 16, X2); buffer.writei16(Tris, Off + 18, Y2); buffer.writef32(Tris, Off + 20, IZ2 * InvA)
	buffer.writeu32(Tris, Off + 24, PackedColor)
	const BOff = Count * 4 :: number
	buffer.writeu16(Out.UntexBounds, BOff, MinY); buffer.writeu16(Out.UntexBounds, BOff + 2, MaxY)
	const Cost = math.floor((MaxX - MinX + 1) * 0.5 * UNTEX_SPAN_WEIGHT + UNTEX_BASE_COST) :: number
	const RowWorkDiff = Out.RowWorkDiff
	const SOff, EOff = MinY * 4, (MaxY + 1) * 4
	buffer.writei32(RowWorkDiff, SOff, buffer.readi32(RowWorkDiff, SOff) + Cost)
	buffer.writei32(RowWorkDiff, EOff, buffer.readi32(RowWorkDiff, EOff) - Cost)
	Out.UntexCount = Count + 1
end

local function emitTexTriangle(
	Out: StageOutput,
	MaxW: number, MaxH: number,
	X0: number, Y0: number, IZ0: number, U0: number, V0: number,
	X1: number, Y1: number, IZ1: number, U1: number, V1: number,
	X2: number, Y2: number, IZ2: number, U2: number, V2: number,
	PackedColor: number, TextureId: number
)
	const Area = (X2 - X0) * (Y1 - Y0) - (Y2 - Y0) * (X1 - X0) :: number
	if Area <= MIN_TRIANGLE_AREA then return end
	const MinX = math.max(0, math.min(X0, X1, X2)) :: number
	const MaxX = math.min(MaxW, math.max(X0, X1, X2)) :: number
	const MinY = math.max(0, math.min(Y0, Y1, Y2)) :: number
	const MaxY = math.min(MaxH, math.max(Y0, Y1, Y2)) :: number
	if MinX > MaxX or MinY > MaxY then return end

	const Count = Out.TexCount :: number
	if Count >= Out.MaxTex then return end

	const InvA = 1 / Area :: number
	const SZ0, SZ1, SZ2 = IZ0 * InvA, IZ1 * InvA, IZ2 * InvA
	const Off = Count * TEXTURED_STRIDE :: number
	const Tris = Out.TexTris
	buffer.writei16(Tris, Off, X0); buffer.writei16(Tris, Off + 2, Y0); buffer.writef32(Tris, Off + 4, SZ0); buffer.writef32(Tris, Off + 8, SZ0 * U0); buffer.writef32(Tris, Off + 12, SZ0 * V0)
	buffer.writei16(Tris, Off + 16, X1); buffer.writei16(Tris, Off + 18, Y1); buffer.writef32(Tris, Off + 20, SZ1); buffer.writef32(Tris, Off + 24, SZ1 * U1); buffer.writef32(Tris, Off + 28, SZ1 * V1)
	buffer.writei16(Tris, Off + 32, X2); buffer.writei16(Tris, Off + 34, Y2); buffer.writef32(Tris, Off + 36, SZ2); buffer.writef32(Tris, Off + 40, SZ2 * U2); buffer.writef32(Tris, Off + 44, SZ2 * V2)
	buffer.writeu32(Tris, Off + 48, PackedColor); buffer.writeu32(Tris, Off + 52, TextureId)
	const BOff = Count * 4 :: number
	buffer.writeu16(Out.TexBounds, BOff, MinY); buffer.writeu16(Out.TexBounds, BOff + 2, MaxY)
	const Cost = math.floor((MaxX - MinX + 1) * 0.5 * TEX_SPAN_WEIGHT + TEX_BASE_COST) :: number
	const RowWorkDiff = Out.RowWorkDiff
	const SOff, EOff = MinY * 4, (MaxY + 1) * 4
	buffer.writei32(RowWorkDiff, SOff, buffer.readi32(RowWorkDiff, SOff) + Cost)
	buffer.writei32(RowWorkDiff, EOff, buffer.readi32(RowWorkDiff, EOff) - Cost)
	Out.TexCount = Count + 1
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
	if TextureId == 0 then
		emitUntexTriangle(Out, MaxW, MaxH, X0, Y0, IZ0, X1, Y1, IZ1, X2, Y2, IZ2, PackedColor)
		emitUntexTriangle(Out, MaxW, MaxH, X0, Y0, IZ0, X2, Y2, IZ2, X3, Y3, IZ3, PackedColor)
		return
	end
	emitTexTriangle(
		Out, MaxW, MaxH,
		X0, Y0, IZ0, 0, ScaleV,
		X1, Y1, IZ1, 0, 0,
		X2, Y2, IZ2, ScaleU, 0,
		PackedColor, TextureId
	)
	emitTexTriangle(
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
	const IsUntex = (TextureId == 0) :: boolean
	if IsUntex and Out.UntexCount >= Out.MaxUntex then return end
	if not IsUntex and Out.TexCount >= Out.MaxTex then return end

	const PolyVertCount = RenderMath.ClipAndProjectFace(Scratch, Cam, V0Off, V1Off, V2Off, V3Off, ScaleU, ScaleV, IsUntex)
	if PolyVertCount < 3 then
		return
	end

	const Proj = Scratch.ProjectedVertices
	const MaxW, MaxH = Cam.Width - 1, Cam.Height - 1
	const V0X, V0Y, IZ0 = buffer.readf32(Proj, 0), buffer.readf32(Proj, 4), buffer.readf32(Proj, 8)

	if IsUntex then
		for TriIdx = 2, PolyVertCount - 1 do
			const V1O, V2O = (TriIdx - 1) * 24, TriIdx * 24
			emitUntexTriangle(
				Out, MaxW, MaxH,
				V0X, V0Y, IZ0,
				buffer.readf32(Proj, V1O), buffer.readf32(Proj, V1O + 4), buffer.readf32(Proj, V1O + 8),
				buffer.readf32(Proj, V2O), buffer.readf32(Proj, V2O + 4), buffer.readf32(Proj, V2O + 8),
				PackedColor
			)
		end
		return
	end

	const U0, V0 = buffer.readf32(Proj, 12), buffer.readf32(Proj, 16)
	for TriIdx = 2, PolyVertCount - 1 do
		const V1O, V2O = (TriIdx - 1) * 24, TriIdx * 24
		emitTexTriangle(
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
	const PartPos = vector.create(buffer.readf32(PosBuf, CompOff), buffer.readf32(PosBuf, CompOff + 4), buffer.readf32(PosBuf, CompOff + 8))
	const HX, HY, HZ = buffer.readf32(SizeBuf, CompOff) * 0.5, buffer.readf32(SizeBuf, CompOff + 4) * 0.5, buffer.readf32(SizeBuf, CompOff + 8) * 0.5
	const Rel = PartPos - Cam.Pos
	const CenterZ = vector.dot(Rel, Cam.Look) :: number

	const LookZVal = buffer.readf32(DirBuf, DirOff + 8) :: number
	const UpYVal = buffer.readf32(DirBuf, DirOff + 16) :: number
	const RightXVal = buffer.readf32(DirBuf, DirOff + 24) :: number
	const IsIdentityAxis = (LookZVal == -1 and UpYVal == 1 and RightXVal == 1 and Cam.CamColX ~= nil) :: boolean

	local CamR: vector, CamU: vector, CamL: vector
	local MaxZ: number, MinZ: number
	local LCamX: number, LCamY: number, LCamZ: number
	local SunX: number, SunY: number, SunZ: number
	local CenterX: number, CenterY: number

	if IsIdentityAxis then
		const ColX = Cam.CamColX :: vector
		const ColY = Cam.CamColY :: vector
		const ColZ = Cam.CamColZ :: vector
		const RZ, UZ, LZ = ColX.z * HX, ColY.z * HY, -ColZ.z * HZ
		const ExtZ = math.abs(RZ) + math.abs(UZ) + math.abs(LZ) :: number
		MaxZ, MinZ = CenterZ + ExtZ, CenterZ - ExtZ
		if MaxZ < NEAR_CLIP or MinZ > FAR_CLIP then return end

		CenterX, CenterY = vector.dot(Rel, Cam.Right), vector.dot(Rel, Cam.Up)
		CamR, CamU, CamL = ColX * HX, ColY * HY, -ColZ * HZ
		LCamX, LCamY, LCamZ = -Rel.x, -Rel.y, Rel.z
		SunX, SunY, SunZ = SUN_VEC.x, SUN_VEC.y, -SUN_VEC.z
	else
		const LookA = vector.create(buffer.readf32(DirBuf, DirOff), buffer.readf32(DirBuf, DirOff + 4), LookZVal)
		const UpA = vector.create(buffer.readf32(DirBuf, DirOff + 12), UpYVal, buffer.readf32(DirBuf, DirOff + 20))
		const RightA = vector.create(RightXVal, buffer.readf32(DirBuf, DirOff + 28), buffer.readf32(DirBuf, DirOff + 32))

		const WR, WU, WL = RightA * HX, UpA * HY, LookA * HZ
		const RZ, UZ, LZ = vector.dot(WR, Cam.Look), vector.dot(WU, Cam.Look), vector.dot(WL, Cam.Look)
		const ExtZ = math.abs(RZ) + math.abs(UZ) + math.abs(LZ) :: number
		MaxZ, MinZ = CenterZ + ExtZ, CenterZ - ExtZ
		if MaxZ < NEAR_CLIP or MinZ > FAR_CLIP then return end

		CenterX, CenterY = vector.dot(Rel, Cam.Right), vector.dot(Rel, Cam.Up)
		CamR = vector.create(vector.dot(WR, Cam.Right), vector.dot(WR, Cam.Up), RZ)
		CamU = vector.create(vector.dot(WU, Cam.Right), vector.dot(WU, Cam.Up), UZ)
		CamL = vector.create(vector.dot(WL, Cam.Right), vector.dot(WL, Cam.Up), LZ)
		LCamX, LCamY, LCamZ = -vector.dot(Rel, RightA), -vector.dot(Rel, UpA), -vector.dot(Rel, LookA)
		SunX, SunY, SunZ = vector.dot(RightA, SUN_VEC), vector.dot(UpA, SUN_VEC), vector.dot(LookA, SUN_VEC)
	end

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

	const Focal = Cam.FocalLength :: number
	if MinZ >= NEAR_CLIP then
		const SubPixelLimit = 0.25 * MinZ :: number
		if ExtX * Focal < SubPixelLimit and ExtY * Focal < SubPixelLimit then
			return
		end
	end

	-- 14-op add/sub vector tree for all 8 corners
	const CamC = vector.create(CenterX, CenterY, CenterZ)
	const CM, CP = CamC - CamR, CamC + CamR
	const CMM, CMP, CPM, CPP = CM - CamU, CM + CamU, CP - CamU, CP + CamU
	const V1, V2, V3, V4 = CMM + CamL, CPM + CamL, CPP + CamL, CMP + CamL
	const V5, V6, V7, V8 = CMM - CamL, CPM - CamL, CPP - CamL, CMP - CamL

	const AllInside = (
		MinZ >= NEAR_CLIP and MaxZ <= FAR_CLIP
		and (math.abs(CenterX) + ExtX) <= MinZ * Cam.GuardBandX
		and (math.abs(CenterY) + ExtY) <= MinZ * Cam.GuardBandY
	) :: boolean

	if AllInside then
		const HalfW, HalfH = Cam.HalfWidth, Cam.HalfHeight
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
		Frame.CamColX = vector.create(RightVec.x, UpVec.x, LookVec.x)
		Frame.CamColY = vector.create(RightVec.y, UpVec.y, LookVec.y)
		Frame.CamColZ = vector.create(RightVec.z, UpVec.z, LookVec.z)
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
end

--[=[
	Transforms and stages a contiguous slice of entities `[0 .. Slice.Count - 1]` from raw ECS component
	buffers into dual 32-byte untextured and 64-byte textured triangle buffers.
	@param Slice EntitySlice -- Input ECS component slice buffers and count.
	@param Cam CameraFrame -- Cached camera basis and projection frustum planes.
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
		if not bit32.btest(PropReg, FLAG_IS_VISIBLE) then
			continue
		end

		const CompOff = idx * ECS_COMPONENT_STRIDE :: number
		const DirOff = idx * ECS_DIRECTION_STRIDE :: number
		const ShapeId = bit32.band(bit32.rshift(PropReg, 13), 7) :: number
		const TextureId = bit32.band(bit32.rshift(PropReg, 5), 255) :: number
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
			Cam.Pos, Cam.Right, Cam.Up, Cam.Look, SUN_VEC, Cam.GuardBandX, Cam.GuardBandY,
			ProjShapeVerts, Cam.FocalLength, HalfW, HalfH
		)
		if not IsVisible then
			continue
		end

		const IsTrulyUniform = (math.abs(HalfSize.x - HalfSize.y) < 1e-4 and math.abs(HalfSize.y - HalfSize.z) < 1e-4) :: boolean
		const IsAxisAligned = ShapeMesh.IsAxisAligned :: boolean
		const IsUniform = IsAxisAligned or IsTrulyUniform :: boolean
		const HasPositiveAxes = (HalfSize.x > 1e-4 and HalfSize.y > 1e-4 and HalfSize.z > 1e-4) :: boolean
		const InvHalfSize = if not IsUniform
			then vector.create(if HalfSize.x > 1e-4 then 1 / HalfSize.x else 1, if HalfSize.y > 1e-4 then 1 / HalfSize.y else 1, if HalfSize.z > 1e-4 then 1 / HalfSize.z else 1)
			else vector.zero
		const ScaledLocalCam = if (not IsUniform and HasPositiveAxes) then LocalCam * InvHalfSize else LocalCam
		const Faces = ShapeMesh.Faces

		for f = 1, #Faces do
			const Face = Faces[f]
			const FaceNormal = Face.Normal
			local FaceVisible: boolean
			if IsTrulyUniform then
				FaceVisible = vector.dot(LocalCam, FaceNormal) > Face.PlaneDist * HalfSize.x - 1e-3
			elseif IsAxisAligned then
				FaceVisible = if Face.PlaneDist == 0
					then vector.dot(LocalCam, FaceNormal) > -1e-3
					else vector.dot(LocalCam - Face.PointOnFace * HalfSize, FaceNormal) > -1e-3
			elseif HasPositiveAxes then
				FaceVisible = vector.dot(ScaledLocalCam, FaceNormal) > Face.PlaneDist - 1e-3
			else
				FaceVisible = vector.dot(LocalCam - Face.PointOnFace * HalfSize, FaceNormal * InvHalfSize) > -1e-3
			end
			if not FaceVisible then
				continue
			end

			const UnitNormal = if IsUniform then FaceNormal else vector.normalize(FaceNormal * InvHalfSize)
			const Illum = AMBIENT_LIGHT + DIFFUSE_LIGHT * math.max(0, vector.dot(UnitNormal, LocalSun)) :: number
			const PackedColor = packLitColor(PartR, PartG, PartB, Illum)
			const ScaleU = if Face.UAxisIndex == 1 then TileX elseif Face.UAxisIndex == 2 then TileY else TileZ :: number
			const ScaleV = if Face.VAxisIndex == 1 then TileX elseif Face.VAxisIndex == 2 then TileY else TileZ :: number
			const O0, O1, O2, O3 = Face.V0ByteOffset, Face.V1ByteOffset, Face.V2ByteOffset, Face.V3ByteOffset

			if AllInside then
				const X0, Y0, IZ0 = buffer.readf32(ProjShapeVerts, O0), buffer.readf32(ProjShapeVerts, O0 + 4), buffer.readf32(ProjShapeVerts, O0 + 8)
				const X1, Y1, IZ1 = buffer.readf32(ProjShapeVerts, O1), buffer.readf32(ProjShapeVerts, O1 + 4), buffer.readf32(ProjShapeVerts, O1 + 8)
				const X2, Y2, IZ2 = buffer.readf32(ProjShapeVerts, O2), buffer.readf32(ProjShapeVerts, O2 + 4), buffer.readf32(ProjShapeVerts, O2 + 8)
				if O3 >= 0 then
					const X3, Y3, IZ3 = buffer.readf32(ProjShapeVerts, O3), buffer.readf32(ProjShapeVerts, O3 + 4), buffer.readf32(ProjShapeVerts, O3 + 8)
					emitProjectedQuad(Out, MaxW, MaxH, X0, Y0, IZ0, X1, Y1, IZ1, X2, Y2, IZ2, X3, Y3, IZ3, ScaleU, ScaleV, PackedColor, TextureId)
				elseif TextureId == 0 then
					emitUntexTriangle(Out, MaxW, MaxH, X0, Y0, IZ0, X1, Y1, IZ1, X2, Y2, IZ2, PackedColor)
				else
					emitTexTriangle(Out, MaxW, MaxH, X0, Y0, IZ0, 0, ScaleV, X1, Y1, IZ1, 0, 0, X2, Y2, IZ2, ScaleU, ScaleV, PackedColor, TextureId)
				end
			else
				submitClippedFace(Scratch, Cam, Out, O0, O1, O2, O3, ScaleU, ScaleV, PackedColor, TextureId)
			end
		end
	end

	return Out.UntexCount, Out.TexCount
end

--[=[
	Convenience wrapper staging all entities in an ECSStorage synchronously into dual 32B/64B buffers.
	@param Storage ECSMain.ECSStorage -- Source ECS storage to stage.
	@param Cam CameraFrame -- Cached camera basis and projection frustum planes.
	@param Scratch StageScratch -- Pre-allocated vertex and clip scratch buffers.
	@param Out StageOutput -- Output dual-stream triangle buffers and row-work accumulator.
	@return (number, number) -- (UntexTriangleCount, TexTriangleCount).
]=]
function RenderEntityStageHelper.StageEntitiesDual(
	Storage: ECSMain.ECSStorage,
	Cam: CameraFrame,
	Scratch: StageScratch,
	Out: StageOutput
): (number, number)
	const EntityCount = Storage.ECSData.GetCounts().EntityECSCount :: number
	if EntityCount <= 0 then
		Out.UntexCount = 0
		Out.TexCount = 0
		return 0, 0
	end
	DefaultEntitySlice.Count = EntityCount
	DefaultEntitySlice.PosBuf = Storage.PositionData.GetData()
	DefaultEntitySlice.SizeBuf = Storage.SizeData.GetData()
	DefaultEntitySlice.DirBuf = Storage.DirectionsData.GetData()
	DefaultEntitySlice.VisBuf = Storage.VisualData.GetData()
	DefaultEntitySlice.PropBuf = Storage.PropertiesData.GetData()
	return RenderEntityStageHelper.StageEntitySlice(DefaultEntitySlice, Cam, Scratch, Out)
end

return RenderEntityStageHelper
