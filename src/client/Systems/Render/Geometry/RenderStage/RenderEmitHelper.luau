--!strict
--!optimize 2

--[=[
	@class RenderEmitHelper
	Triangle/quad staging serializers, lighting color packers, and clipped-face
	emitters feeding dual untextured (`32B`) and textured (`64B`) geometry streams.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")

-- Libraries --
const RenderConfig = require(SharedFolder:WaitForChild("Configs"):WaitForChild("RenderConfig"))
const RenderMath = require(script.Parent.Parent:WaitForChild("RenderMath"))

-- Configs --
const AMBIENT_LIGHT = RenderConfig.AmbientLight :: number
const DIFFUSE_LIGHT = 1 - AMBIENT_LIGHT :: number
const INV_DIFFUSE_LIGHT = 1 / math.max(DIFFUSE_LIGHT, 1e-4) :: number
const MIN_TRIANGLE_AREA = RenderConfig.MinTriangleArea :: number
const UNTEXTURED_STRIDE = RenderConfig.UntexturedBufferLayoutSize :: number
const TEXTURED_STRIDE = RenderConfig.RenderBufferLayoutSize :: number
const UNTEX_SPAN_WEIGHT = RenderConfig.UntexturedRowSpanWeight :: number
const UNTEX_BASE_COST = RenderConfig.UntexturedRowBaseCost :: number
const TEX_SPAN_WEIGHT = RenderConfig.TexturedRowSpanWeight :: number
const TEX_BASE_COST = RenderConfig.TexturedRowBaseCost :: number
const MAX_STAGE_CAP = 32768 :: number

export type StageOutput = {
	UntexTris: buffer, UntexBounds: buffer, UntexCount: number, MaxUntex: number,
	TexTris: buffer, TexBounds: buffer, TexCount: number, MaxTex: number, RowWorkDiff: buffer,
	BandMinY: number?, BandMaxY: number?, SkipRowWork: boolean?,
}

-- Variables --
local AmbR, AmbG, AmbB = AMBIENT_LIGHT, AMBIENT_LIGHT, AMBIENT_LIGHT
local DirR, DirG, DirB = DIFFUSE_LIGHT, DIFFUSE_LIGHT, DIFFUSE_LIGHT

-- Tables --
const IdTexColors = table.create(6, 0xFFFFFFFF) :: { number }
const IdMulR, IdMulG, IdMulB = table.create(6, 1) :: { number }, table.create(6, 1) :: { number }, table.create(6, 1) :: { number }

local RenderEmitHelper = { IdTexColors = IdTexColors }

-- Local Functions --
local function GrowUntexStage(Out: StageOutput, Required: number): boolean
	const CurMax = Out.MaxUntex :: number
	if CurMax >= MAX_STAGE_CAP then return false end
	local NewMax = math.max(64, CurMax * 2) :: number
	while NewMax < Required and NewMax < MAX_STAGE_CAP do
		NewMax *= 2
	end
	NewMax = math.min(NewMax, MAX_STAGE_CAP)
	if NewMax < Required then return false end
	const NewTris = buffer.create(NewMax * UNTEXTURED_STRIDE)
	const NewBounds = buffer.create(NewMax * 4)
	const Active = Out.UntexCount :: number
	if Active > 0 then
		buffer.copy(NewTris, 0, Out.UntexTris, 0, Active * UNTEXTURED_STRIDE)
		buffer.copy(NewBounds, 0, Out.UntexBounds, 0, Active * 4)
	end
	Out.UntexTris, Out.UntexBounds, Out.MaxUntex = NewTris, NewBounds, NewMax
	return true
end

local function GrowTexStage(Out: StageOutput, Required: number): boolean
	const CurMax = Out.MaxTex :: number
	if CurMax >= MAX_STAGE_CAP then return false end
	local NewMax = math.max(64, CurMax * 2) :: number
	while NewMax < Required and NewMax < MAX_STAGE_CAP do
		NewMax *= 2
	end
	NewMax = math.min(NewMax, MAX_STAGE_CAP)
	if NewMax < Required then return false end
	const NewTris = buffer.create(NewMax * TEXTURED_STRIDE)
	const NewBounds = buffer.create(NewMax * 4)
	const Active = Out.TexCount :: number
	if Active > 0 then
		buffer.copy(NewTris, 0, Out.TexTris, 0, Active * TEXTURED_STRIDE)
		buffer.copy(NewBounds, 0, Out.TexBounds, 0, Active * 4)
	end
	Out.TexTris, Out.TexBounds, Out.MaxTex = NewTris, NewBounds, NewMax
	return true
end

-- Functions --
-- ============================================================================
-- 1. LIGHTING & COLOR PACKING
-- ============================================================================

--[=[
	Sets active ambient and directional RGB multipliers for stage color packing.
	@param AR number -- Ambient red multiplier.
	@param AG number -- Ambient green multiplier.
	@param AB number -- Ambient blue multiplier.
	@param DR number -- Directional red multiplier.
	@param DG number -- Directional green multiplier.
	@param DB number -- Directional blue multiplier.
]=]
function RenderEmitHelper.SetLightColors(AR: number, AG: number, AB: number, DR: number, DG: number, DB: number)
	AmbR, AmbG, AmbB = AR, AG, AB
	DirR, DirG, DirB = DR, DG, DB
end

--[=[
	Packs an opaque ABGR `u32` from `(R, G, B)` and scalar `Illumination` (`Ambient + Diffuse * Ndl`).
	@param R number -- Base red channel (`0..255`).
	@param G number -- Base green channel (`0..255`).
	@param B number -- Base blue channel (`0..255`).
	@param Illumination number -- Combined scalar illumination.
	@return number -- Packed `0xAABBGGRR` color.
]=]
function RenderEmitHelper.PackLitColor(R: number, G: number, B: number, Illumination: number): number
	const Ndl = math.max(0, (Illumination - AMBIENT_LIGHT) * INV_DIFFUSE_LIGHT) :: number
	return bit32.bor(
		math.clamp(math.floor(R * (AmbR + DirR * Ndl)), 0, 255),
		bit32.lshift(math.clamp(math.floor(G * (AmbG + DirG * Ndl)), 0, 255), 8),
		bit32.lshift(math.clamp(math.floor(B * (AmbB + DirB * Ndl)), 0, 255), 16),
		0xFF000000
	)
end

--[=[
	Packs an opaque ABGR `u32` directly from `(R, G, B)` and raw `N dot L` without scalar encode/decode.
	@param R number -- Base red channel (`0..255`).
	@param G number -- Base green channel (`0..255`).
	@param B number -- Base blue channel (`0..255`).
	@param Ndl number -- Raw Lambertian `N dot L` term.
	@return number -- Packed `0xAABBGGRR` color.
]=]
function RenderEmitHelper.PackLitColorFromNdl(R: number, G: number, B: number, Ndl: number): number
	const ClampedNdl = if Ndl > 0 then Ndl else 0 :: number
	return bit32.bor(
		math.clamp(math.floor(R * (AmbR + DirR * ClampedNdl)), 0, 255),
		bit32.lshift(math.clamp(math.floor(G * (AmbG + DirG * ClampedNdl)), 0, 255), 8),
		bit32.lshift(math.clamp(math.floor(B * (AmbB + DirB * ClampedNdl)), 0, 255), 16),
		0xFF000000
	)
end

--[=[
	Precomputes per-frame light multipliers and fullbright textured colors for all 6 identity-axis cube faces.
	@param SunVec vector -- Normalized world-space sun direction vector.
]=]
function RenderEmitHelper.SyncIdentityCubeLight(SunVec: vector)
	const SX, SY, SZ = SunVec.x, SunVec.y, -SunVec.z
	const N1, N2 = if SZ > 0 then SZ else 0, if -SZ > 0 then -SZ else 0
	const N3, N4 = if SY > 0 then SY else 0, if -SY > 0 then -SY else 0
	const N5, N6 = if SX > 0 then SX else 0, if -SX > 0 then -SX else 0
	IdMulR[1], IdMulG[1], IdMulB[1] = AmbR + DirR * N1, AmbG + DirG * N1, AmbB + DirB * N1
	IdMulR[2], IdMulG[2], IdMulB[2] = AmbR + DirR * N2, AmbG + DirG * N2, AmbB + DirB * N2
	IdMulR[3], IdMulG[3], IdMulB[3] = AmbR + DirR * N3, AmbG + DirG * N3, AmbB + DirB * N3
	IdMulR[4], IdMulG[4], IdMulB[4] = AmbR + DirR * N4, AmbG + DirG * N4, AmbB + DirB * N4
	IdMulR[5], IdMulG[5], IdMulB[5] = AmbR + DirR * N5, AmbG + DirG * N5, AmbB + DirB * N5
	IdMulR[6], IdMulG[6], IdMulB[6] = AmbR + DirR * N6, AmbG + DirG * N6, AmbB + DirB * N6
	for Face = 1, 6 do
		IdTexColors[Face] = bit32.bor(
			math.clamp(math.floor(255 * IdMulR[Face]), 0, 255),
			bit32.lshift(math.clamp(math.floor(255 * IdMulG[Face]), 0, 255), 8),
			bit32.lshift(math.clamp(math.floor(255 * IdMulB[Face]), 0, 255), 16), 0xFF000000
		)
	end
end

--[=[
	Packs an opaque ABGR `u32` for an identity-axis cube face (`1..6`: `+Z, -Z, +Y, -Y, +X, -X`).
	@param R number -- Base red channel (`0..255`).
	@param G number -- Base green channel (`0..255`).
	@param B number -- Base blue channel (`0..255`).
	@param TextureId number -- Texture identifier (`0` for untextured).
	@param Face number -- Cube face index (`1..6`).
	@return number -- Packed `0xAABBGGRR` color.
]=]
function RenderEmitHelper.PackIdentityCubeFace(R: number, G: number, B: number, TextureId: number, Face: number): number
	if TextureId > 0 then return IdTexColors[Face] end
	return bit32.bor(
		math.clamp(math.floor(R * IdMulR[Face]), 0, 255),
		bit32.lshift(math.clamp(math.floor(G * IdMulG[Face]), 0, 255), 8),
		bit32.lshift(math.clamp(math.floor(B * IdMulB[Face]), 0, 255), 16), 0xFF000000
	)
end

-- ============================================================================
-- 2. TRIANGLE, QUAD & CLIPPED FACE EMISSION
-- ============================================================================

--[=[
	Emits one projected untextured triangle (`32B` layout) and updates row cost diffs.
	@param Out StageOutput -- Destination stage output buffers.
	@param MaxW number -- Clamped screen max X (`Width - 1`).
	@param MaxH number -- Clamped screen max Y (`Height - 1`).
	@param X0 number -- Vertex 0 screen X.
	@param Y0 number -- Vertex 0 screen Y.
	@param IZ0 number -- Vertex 0 inverse Z.
	@param X1 number -- Vertex 1 screen X.
	@param Y1 number -- Vertex 1 screen Y.
	@param IZ1 number -- Vertex 1 inverse Z.
	@param X2 number -- Vertex 2 screen X.
	@param Y2 number -- Vertex 2 screen Y.
	@param IZ2 number -- Vertex 2 inverse Z.
	@param PackedColor number -- Packed `0xAABBGGRR` triangle color.
]=]
function RenderEmitHelper.EmitUntexTriangle(
	Out: StageOutput, MaxW: number, MaxH: number,
	X0: number, Y0: number, IZ0: number,
	X1: number, Y1: number, IZ1: number,
	X2: number, Y2: number, IZ2: number,
	PackedColor: number
)
	const SignedDoubleTriangleArea = (X2 - X0) * (Y1 - Y0) - (Y2 - Y0) * (X1 - X0) :: number
	if SignedDoubleTriangleArea <= MIN_TRIANGLE_AREA then
		return
	end
	const MinX, MaxX = math.max(0, math.min(X0, X1, X2)), math.min(MaxW, math.max(X0, X1, X2))
	const MinY, MaxY = math.max(Out.BandMinY or 0, math.min(Y0, Y1, Y2)), math.min(Out.BandMaxY or MaxH, math.max(Y0, Y1, Y2))
	const FirstOddY = bit32.bor(MinY, 1) :: number
	const LastOddY = if bit32.band(MaxY, 1) == 1 then MaxY else MaxY - 1 :: number
	if MinX > MaxX or FirstOddY > LastOddY then
		return
	end

	const Count = Out.UntexCount :: number
	if Count >= Out.MaxUntex and not GrowUntexStage(Out, Count + 1) then
		return
	end
	const InverseTriangleArea = 1 / SignedDoubleTriangleArea :: number
	const Off, Tris = Count * UNTEXTURED_STRIDE, Out.UntexTris
	buffer.writei16(Tris, Off, X0); buffer.writei16(Tris, Off + 2, Y0); buffer.writef32(Tris, Off + 4, IZ0 * InverseTriangleArea)
	buffer.writei16(Tris, Off + 8, X1); buffer.writei16(Tris, Off + 10, Y1); buffer.writef32(Tris, Off + 12, IZ1 * InverseTriangleArea)
	buffer.writei16(Tris, Off + 16, X2); buffer.writei16(Tris, Off + 18, Y2); buffer.writef32(Tris, Off + 20, IZ2 * InverseTriangleArea)
	buffer.writeu32(Tris, Off + 24, PackedColor)
	const BOff = Count * 4 :: number
	buffer.writeu16(Out.UntexBounds, BOff, FirstOddY); buffer.writeu16(Out.UntexBounds, BOff + 2, LastOddY)

	if not Out.SkipRowWork then
		const Cost = math.floor((MaxX - MinX + 1) * 0.5 * UNTEX_SPAN_WEIGHT + UNTEX_BASE_COST) :: number
		const RowWorkDiff = Out.RowWorkDiff
		const SOff, EOff = FirstOddY * 4, (LastOddY + 1) * 4
		buffer.writei32(RowWorkDiff, SOff, buffer.readi32(RowWorkDiff, SOff) + Cost)
		buffer.writei32(RowWorkDiff, EOff, buffer.readi32(RowWorkDiff, EOff) - Cost)
	end
	Out.UntexCount = Count + 1
end

--[=[
	Emits one projected perspective-textured triangle (`64B` layout) and updates row cost diffs.
	@param Out StageOutput -- Destination stage output buffers.
	@param MaxW number -- Clamped screen max X (`Width - 1`).
	@param MaxH number -- Clamped screen max Y (`Height - 1`).
	@param X0 number -- Vertex 0 screen X.
	@param Y0 number -- Vertex 0 screen Y.
	@param IZ0 number -- Vertex 0 inverse Z.
	@param U0 number -- Vertex 0 U coordinate.
	@param V0 number -- Vertex 0 V coordinate.
	@param X1 number -- Vertex 1 screen X.
	@param Y1 number -- Vertex 1 screen Y.
	@param IZ1 number -- Vertex 1 inverse Z.
	@param U1 number -- Vertex 1 U coordinate.
	@param V1 number -- Vertex 1 V coordinate.
	@param X2 number -- Vertex 2 screen X.
	@param Y2 number -- Vertex 2 screen Y.
	@param IZ2 number -- Vertex 2 inverse Z.
	@param U2 number -- Vertex 2 U coordinate.
	@param V2 number -- Vertex 2 V coordinate.
	@param PackedColor number -- Packed `0xAABBGGRR` triangle color multiplier.
	@param TextureId number -- Numeric `TextureTable` identifier.
]=]
function RenderEmitHelper.EmitTexTriangle(
	Out: StageOutput, MaxW: number, MaxH: number,
	X0: number, Y0: number, IZ0: number, U0: number, V0: number,
	X1: number, Y1: number, IZ1: number, U1: number, V1: number,
	X2: number, Y2: number, IZ2: number, U2: number, V2: number,
	PackedColor: number, TextureId: number
)
	const SignedDoubleTriangleArea = (X2 - X0) * (Y1 - Y0) - (Y2 - Y0) * (X1 - X0) :: number
	if SignedDoubleTriangleArea <= MIN_TRIANGLE_AREA then
		return
	end
	const MinX, MaxX = math.max(0, math.min(X0, X1, X2)), math.min(MaxW, math.max(X0, X1, X2))
	const MinY, MaxY = math.max(Out.BandMinY or 0, math.min(Y0, Y1, Y2)), math.min(Out.BandMaxY or MaxH, math.max(Y0, Y1, Y2))
	const FirstOddY = bit32.bor(MinY, 1) :: number
	const LastOddY = if bit32.band(MaxY, 1) == 1 then MaxY else MaxY - 1 :: number
	if MinX > MaxX or FirstOddY > LastOddY then
		return
	end

	const Count = Out.TexCount :: number
	if Count >= Out.MaxTex and not GrowTexStage(Out, Count + 1) then
		return
	end
	const InverseTriangleArea = 1 / SignedDoubleTriangleArea :: number
	const SZ0, SZ1, SZ2 = IZ0 * InverseTriangleArea, IZ1 * InverseTriangleArea, IZ2 * InverseTriangleArea
	const Off, Tris = Count * TEXTURED_STRIDE, Out.TexTris
	buffer.writei16(Tris, Off, X0); buffer.writei16(Tris, Off + 2, Y0); buffer.writef32(Tris, Off + 4, SZ0)
	buffer.writef32(Tris, Off + 8, SZ0 * U0); buffer.writef32(Tris, Off + 12, SZ0 * V0)
	buffer.writei16(Tris, Off + 16, X1); buffer.writei16(Tris, Off + 18, Y1); buffer.writef32(Tris, Off + 20, SZ1)
	buffer.writef32(Tris, Off + 24, SZ1 * U1); buffer.writef32(Tris, Off + 28, SZ1 * V1)
	buffer.writei16(Tris, Off + 32, X2); buffer.writei16(Tris, Off + 34, Y2); buffer.writef32(Tris, Off + 36, SZ2)
	buffer.writef32(Tris, Off + 40, SZ2 * U2); buffer.writef32(Tris, Off + 44, SZ2 * V2)
	buffer.writeu32(Tris, Off + 48, PackedColor); buffer.writeu32(Tris, Off + 52, TextureId)
	const BOff = Count * 4 :: number
	buffer.writeu16(Out.TexBounds, BOff, FirstOddY); buffer.writeu16(Out.TexBounds, BOff + 2, LastOddY)

	if not Out.SkipRowWork then
		const Cost = math.floor((MaxX - MinX + 1) * 0.5 * TEX_SPAN_WEIGHT + TEX_BASE_COST) :: number
		const RowWorkDiff = Out.RowWorkDiff
		const SOff, EOff = FirstOddY * 4, (LastOddY + 1) * 4
		buffer.writei32(RowWorkDiff, SOff, buffer.readi32(RowWorkDiff, SOff) + Cost)
		buffer.writei32(RowWorkDiff, EOff, buffer.readi32(RowWorkDiff, EOff) - Cost)
	end
	Out.TexCount = Count + 1
end

--[=[
	Emits two triangles forming an unclipped projected quad.
	@param Out StageOutput -- Destination stage output buffers.
	@param MaxW number -- Clamped screen max X (`Width - 1`).
	@param MaxH number -- Clamped screen max Y (`Height - 1`).
	@param X0 number -- Corner 0 screen X.
	@param Y0 number -- Corner 0 screen Y.
	@param IZ0 number -- Corner 0 inverse Z.
	@param X1 number -- Corner 1 screen X.
	@param Y1 number -- Corner 1 screen Y.
	@param IZ1 number -- Corner 1 inverse Z.
	@param X2 number -- Corner 2 screen X.
	@param Y2 number -- Corner 2 screen Y.
	@param IZ2 number -- Corner 2 inverse Z.
	@param X3 number -- Corner 3 screen X.
	@param Y3 number -- Corner 3 screen Y.
	@param IZ3 number -- Corner 3 inverse Z.
	@param ScaleU number -- Horizontal UV tiling scale.
	@param ScaleV number -- Vertical UV tiling scale.
	@param PackedColor number -- Packed `0xAABBGGRR` face color.
	@param TextureId number -- Numeric `TextureTable` identifier (`0` if untextured).
]=]
function RenderEmitHelper.EmitProjectedQuad(
	Out: StageOutput, MaxW: number, MaxH: number,
	X0: number, Y0: number, IZ0: number,
	X1: number, Y1: number, IZ1: number,
	X2: number, Y2: number, IZ2: number,
	X3: number, Y3: number, IZ3: number,
	ScaleU: number, ScaleV: number, PackedColor: number, TextureId: number
)
	if TextureId == 0 then
		local Count = Out.UntexCount :: number
		if Count + 2 > Out.MaxUntex then
			GrowUntexStage(Out, Count + 2)
		end
		const MaxUntex = Out.MaxUntex :: number
		const ClampMinY: number, ClampMaxY: number = Out.BandMinY or 0, Out.BandMaxY or MaxH
		const RecordWork = (not Out.SkipRowWork) :: boolean
		const Tris, Bounds, RowWorkDiff = Out.UntexTris, Out.UntexBounds, Out.RowWorkDiff
		const AreaA = (X2 - X0) * (Y1 - Y0) - (Y2 - Y0) * (X1 - X0) :: number
		if AreaA > MIN_TRIANGLE_AREA and Count < MaxUntex then
			const MinXA, MaxXA = math.max(0, math.min(X0, X1, X2)), math.min(MaxW, math.max(X0, X1, X2))
			const MinYA, MaxYA = math.max(ClampMinY, math.min(Y0, Y1, Y2)), math.min(ClampMaxY, math.max(Y0, Y1, Y2))
			const FirstOddYA = bit32.bor(MinYA, 1) :: number
			const LastOddYA = if bit32.band(MaxYA, 1) == 1 then MaxYA else MaxYA - 1 :: number
			if MinXA <= MaxXA and FirstOddYA <= LastOddYA then
				const InvA, Off = 1 / AreaA, Count * UNTEXTURED_STRIDE
				buffer.writei16(Tris, Off, X0); buffer.writei16(Tris, Off + 2, Y0); buffer.writef32(Tris, Off + 4, IZ0 * InvA)
				buffer.writei16(Tris, Off + 8, X1); buffer.writei16(Tris, Off + 10, Y1); buffer.writef32(Tris, Off + 12, IZ1 * InvA)
				buffer.writei16(Tris, Off + 16, X2); buffer.writei16(Tris, Off + 18, Y2); buffer.writef32(Tris, Off + 20, IZ2 * InvA)
				buffer.writeu32(Tris, Off + 24, PackedColor)
				const BOff = Count * 4 :: number
				buffer.writeu16(Bounds, BOff, FirstOddYA); buffer.writeu16(Bounds, BOff + 2, LastOddYA)
				if RecordWork then
					const Cost = math.floor((MaxXA - MinXA + 1) * 0.5 * UNTEX_SPAN_WEIGHT + UNTEX_BASE_COST) :: number
					const SOff, EOff = FirstOddYA * 4, (LastOddYA + 1) * 4
					buffer.writei32(RowWorkDiff, SOff, buffer.readi32(RowWorkDiff, SOff) + Cost)
					buffer.writei32(RowWorkDiff, EOff, buffer.readi32(RowWorkDiff, EOff) - Cost)
				end
				Count += 1
			end
		end
		const AreaB = (X3 - X0) * (Y2 - Y0) - (Y3 - Y0) * (X2 - X0) :: number
		if AreaB > MIN_TRIANGLE_AREA and Count < MaxUntex then
			const MinXB, MaxXB = math.max(0, math.min(X0, X2, X3)), math.min(MaxW, math.max(X0, X2, X3))
			const MinYB, MaxYB = math.max(ClampMinY, math.min(Y0, Y2, Y3)), math.min(ClampMaxY, math.max(Y0, Y2, Y3))
			const FirstOddYB = bit32.bor(MinYB, 1) :: number
			const LastOddYB = if bit32.band(MaxYB, 1) == 1 then MaxYB else MaxYB - 1 :: number
			if MinXB <= MaxXB and FirstOddYB <= LastOddYB then
				const InvB, Off = 1 / AreaB, Count * UNTEXTURED_STRIDE
				buffer.writei16(Tris, Off, X0); buffer.writei16(Tris, Off + 2, Y0); buffer.writef32(Tris, Off + 4, IZ0 * InvB)
				buffer.writei16(Tris, Off + 8, X2); buffer.writei16(Tris, Off + 10, Y2); buffer.writef32(Tris, Off + 12, IZ2 * InvB)
				buffer.writei16(Tris, Off + 16, X3); buffer.writei16(Tris, Off + 18, Y3); buffer.writef32(Tris, Off + 20, IZ3 * InvB)
				buffer.writeu32(Tris, Off + 24, PackedColor)
				const BOff = Count * 4 :: number
				buffer.writeu16(Bounds, BOff, FirstOddYB); buffer.writeu16(Bounds, BOff + 2, LastOddYB)
				if RecordWork then
					const Cost = math.floor((MaxXB - MinXB + 1) * 0.5 * UNTEX_SPAN_WEIGHT + UNTEX_BASE_COST) :: number
					const SOff, EOff = FirstOddYB * 4, (LastOddYB + 1) * 4
					buffer.writei32(RowWorkDiff, SOff, buffer.readi32(RowWorkDiff, SOff) + Cost)
					buffer.writei32(RowWorkDiff, EOff, buffer.readi32(RowWorkDiff, EOff) - Cost)
				end
				Count += 1
			end
		end
		Out.UntexCount = Count
		return
	end
	RenderEmitHelper.EmitTexTriangle(
		Out, MaxW, MaxH, X0, Y0, IZ0, 0, ScaleV, X1, Y1, IZ1, 0, 0, X2, Y2, IZ2, ScaleU, 0, PackedColor, TextureId
	)
	RenderEmitHelper.EmitTexTriangle(
		Out, MaxW, MaxH, X0, Y0, IZ0, 0, ScaleV, X2, Y2, IZ2, ScaleU, 0, X3, Y3, IZ3, ScaleU, ScaleV, PackedColor, TextureId
	)
end

--[=[
	Clips a triangle or quad face against the guard-band frustum and emits the resulting triangle fan.
	@param Scratch RenderMath.ClipScratch -- Reusable clipping/projection scratch buffers.
	@param Cam RenderMath.CameraFrame -- Active camera projection state.
	@param Out StageOutput -- Destination stage output buffers.
	@param V0Off number -- Corner 0 byte offset in `Scratch.ScreenVertices`.
	@param V1Off number -- Corner 1 byte offset in `Scratch.ScreenVertices`.
	@param V2Off number -- Corner 2 byte offset in `Scratch.ScreenVertices`.
	@param V3Off number -- Corner 3 byte offset in `Scratch.ScreenVertices` (`-1` for triangles).
	@param ScaleU number -- Horizontal UV tiling scale.
	@param ScaleV number -- Vertical UV tiling scale.
	@param PackedColor number -- Packed `0xAABBGGRR` face color.
	@param TextureId number -- Numeric `TextureTable` identifier (`0` if untextured).
]=]
function RenderEmitHelper.SubmitClippedFace(
	Scratch: RenderMath.ClipScratch, Cam: RenderMath.CameraFrame, Out: StageOutput,
	V0Off: number, V1Off: number, V2Off: number, V3Off: number,
	ScaleU: number, ScaleV: number, PackedColor: number, TextureId: number
)
	const BandMinY = Out.BandMinY
	const BandMaxY = Out.BandMaxY
	if BandMinY ~= nil and BandMaxY ~= nil then
		const SV = Scratch.ScreenVertices
		const Y0: number, Z0: number = buffer.readf32(SV, V0Off + 4), buffer.readf32(SV, V0Off + 8)
		const Y1: number, Z1: number = buffer.readf32(SV, V1Off + 4), buffer.readf32(SV, V1Off + 8)
		const Y2: number, Z2: number = buffer.readf32(SV, V2Off + 4), buffer.readf32(SV, V2Off + 8)
		const Y3: number, Z3: number = buffer.readf32(SV, V3Off + 4), buffer.readf32(SV, V3Off + 8)
		const InvFocal = (1 / Cam.FocalLength) :: number
		const HalfH = Cam.HalfHeight :: number
		const TopSlope = ((HalfH - BandMinY + 1) * InvFocal) :: number
		if Y0 > TopSlope * Z0 and Y1 > TopSlope * Z1 and Y2 > TopSlope * Z2 and Y3 > TopSlope * Z3 then
			return
		end
		const BotSlope = ((HalfH - BandMaxY - 2) * InvFocal) :: number
		if Y0 < BotSlope * Z0 and Y1 < BotSlope * Z1 and Y2 < BotSlope * Z2 and Y3 < BotSlope * Z3 then
			return
		end
	end

	const IsUntex = (TextureId == 0) :: boolean
	if IsUntex then
		if Out.UntexCount >= Out.MaxUntex and not GrowUntexStage(Out, Out.UntexCount + 2) then
			return
		end
	elseif Out.TexCount >= Out.MaxTex and not GrowTexStage(Out, Out.TexCount + 2) then
		return
	end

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
			RenderEmitHelper.EmitUntexTriangle(
				Out, MaxW, MaxH, V0X, V0Y, IZ0,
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
		RenderEmitHelper.EmitTexTriangle(
			Out, MaxW, MaxH, V0X, V0Y, IZ0, U0, V0,
			buffer.readf32(Proj, V1O), buffer.readf32(Proj, V1O + 4), buffer.readf32(Proj, V1O + 8),
			buffer.readf32(Proj, V1O + 12), buffer.readf32(Proj, V1O + 16),
			buffer.readf32(Proj, V2O), buffer.readf32(Proj, V2O + 4), buffer.readf32(Proj, V2O + 8),
			buffer.readf32(Proj, V2O + 12), buffer.readf32(Proj, V2O + 16),
			PackedColor, TextureId
		)
	end
end

return RenderEmitHelper
