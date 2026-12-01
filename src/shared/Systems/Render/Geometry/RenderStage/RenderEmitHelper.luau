--!strict
--!native
--!optimize 2

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Imports --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const RenderConfig = require(SharedFolder:WaitForChild("Configs"):WaitForChild("RenderConfig"))
const RenderMath = require(script.Parent.Parent:WaitForChild("RenderMath"))

-- Settings --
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

export type StageOutput = {
	UntexTris: buffer, UntexBounds: buffer, UntexCount: number, MaxUntex: number,
	TexTris: buffer, TexBounds: buffer, TexCount: number, MaxTex: number, RowWorkDiff: buffer,
}

-- Variables --
local AmbR, AmbG, AmbB = AMBIENT_LIGHT, AMBIENT_LIGHT, AMBIENT_LIGHT
local DirR, DirG, DirB = DIFFUSE_LIGHT, DIFFUSE_LIGHT, DIFFUSE_LIGHT
const IdTexColors = table.create(6, 0xFFFFFFFF) :: { number }
const IdMulR, IdMulG, IdMulB = table.create(6, 1) :: { number }, table.create(6, 1) :: { number }, table.create(6, 1) :: { number }

local RenderEmitHelper = { IdTexColors = IdTexColors }

-- Functions --

--[=[
	Sets active ambient and directional RGB multipliers for stage color packing.
]=]
function RenderEmitHelper.SetLightColors(AR: number, AG: number, AB: number, DR: number, DG: number, DB: number)
	AmbR, AmbG, AmbB = AR, AG, AB
	DirR, DirG, DirB = DR, DG, DB
end

--[=[
	Packs an opaque ABGR `u32` from `(R, G, B)` and scalar `Illumination` (`Ambient + Diffuse * Ndl`).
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
]=]
function RenderEmitHelper.PackIdentityCubeFace(R: number, G: number, B: number, TextureId: number, Face: number): number
	if TextureId > 0 then return IdTexColors[Face] end
	return bit32.bor(
		math.clamp(math.floor(R * IdMulR[Face]), 0, 255),
		bit32.lshift(math.clamp(math.floor(G * IdMulG[Face]), 0, 255), 8),
		bit32.lshift(math.clamp(math.floor(B * IdMulB[Face]), 0, 255), 16), 0xFF000000
	)
end

--[=[
	Emits one projected untextured triangle (`32B` layout) and updates row cost diffs.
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
	const MinY, MaxY = math.max(0, math.min(Y0, Y1, Y2)), math.min(MaxH, math.max(Y0, Y1, Y2))
	if MinX > MaxX or MinY > MaxY then
		return
	end

	const Count = Out.UntexCount :: number
	if Count >= Out.MaxUntex then
		return
	end
	const InverseTriangleArea = 1 / SignedDoubleTriangleArea :: number
	const Off, Tris = Count * UNTEXTURED_STRIDE, Out.UntexTris
	buffer.writei16(Tris, Off, X0); buffer.writei16(Tris, Off + 2, Y0); buffer.writef32(Tris, Off + 4, IZ0 * InverseTriangleArea)
	buffer.writei16(Tris, Off + 8, X1); buffer.writei16(Tris, Off + 10, Y1); buffer.writef32(Tris, Off + 12, IZ1 * InverseTriangleArea)
	buffer.writei16(Tris, Off + 16, X2); buffer.writei16(Tris, Off + 18, Y2); buffer.writef32(Tris, Off + 20, IZ2 * InverseTriangleArea)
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

--[=[
	Emits one projected perspective-textured triangle (`64B` layout) and updates row cost diffs.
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
	const MinY, MaxY = math.max(0, math.min(Y0, Y1, Y2)), math.min(MaxH, math.max(Y0, Y1, Y2))
	if MinX > MaxX or MinY > MaxY then
		return
	end

	const Count = Out.TexCount :: number
	if Count >= Out.MaxTex then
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
	buffer.writeu16(Out.TexBounds, BOff, MinY); buffer.writeu16(Out.TexBounds, BOff + 2, MaxY)

	const Cost = math.floor((MaxX - MinX + 1) * 0.5 * TEX_SPAN_WEIGHT + TEX_BASE_COST) :: number
	const RowWorkDiff = Out.RowWorkDiff
	const SOff, EOff = MinY * 4, (MaxY + 1) * 4
	buffer.writei32(RowWorkDiff, SOff, buffer.readi32(RowWorkDiff, SOff) + Cost)
	buffer.writei32(RowWorkDiff, EOff, buffer.readi32(RowWorkDiff, EOff) - Cost)
	Out.TexCount = Count + 1
end

--[=[
	Emits two triangles forming an unclipped projected quad.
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
		const MaxUntex = Out.MaxUntex :: number
		const Tris, Bounds, RowWorkDiff = Out.UntexTris, Out.UntexBounds, Out.RowWorkDiff
		const AreaA = (X2 - X0) * (Y1 - Y0) - (Y2 - Y0) * (X1 - X0) :: number
		if AreaA > MIN_TRIANGLE_AREA and Count < MaxUntex then
			const MinXA, MaxXA = math.max(0, math.min(X0, X1, X2)), math.min(MaxW, math.max(X0, X1, X2))
			const MinYA, MaxYA = math.max(0, math.min(Y0, Y1, Y2)), math.min(MaxH, math.max(Y0, Y1, Y2))
			if MinXA <= MaxXA and MinYA <= MaxYA then
				const InvA, Off = 1 / AreaA, Count * UNTEXTURED_STRIDE
				buffer.writei16(Tris, Off, X0); buffer.writei16(Tris, Off + 2, Y0); buffer.writef32(Tris, Off + 4, IZ0 * InvA)
				buffer.writei16(Tris, Off + 8, X1); buffer.writei16(Tris, Off + 10, Y1); buffer.writef32(Tris, Off + 12, IZ1 * InvA)
				buffer.writei16(Tris, Off + 16, X2); buffer.writei16(Tris, Off + 18, Y2); buffer.writef32(Tris, Off + 20, IZ2 * InvA)
				buffer.writeu32(Tris, Off + 24, PackedColor)
				const BOff = Count * 4 :: number
				buffer.writeu16(Bounds, BOff, MinYA); buffer.writeu16(Bounds, BOff + 2, MaxYA)
				const Cost = math.floor((MaxXA - MinXA + 1) * 0.5 * UNTEX_SPAN_WEIGHT + UNTEX_BASE_COST) :: number
				const SOff, EOff = MinYA * 4, (MaxYA + 1) * 4
				buffer.writei32(RowWorkDiff, SOff, buffer.readi32(RowWorkDiff, SOff) + Cost)
				buffer.writei32(RowWorkDiff, EOff, buffer.readi32(RowWorkDiff, EOff) - Cost)
				Count += 1
			end
		end
		const AreaB = (X3 - X0) * (Y2 - Y0) - (Y3 - Y0) * (X2 - X0) :: number
		if AreaB > MIN_TRIANGLE_AREA and Count < MaxUntex then
			const MinXB, MaxXB = math.max(0, math.min(X0, X2, X3)), math.min(MaxW, math.max(X0, X2, X3))
			const MinYB, MaxYB = math.max(0, math.min(Y0, Y2, Y3)), math.min(MaxH, math.max(Y0, Y2, Y3))
			if MinXB <= MaxXB and MinYB <= MaxYB then
				const InvB, Off = 1 / AreaB, Count * UNTEXTURED_STRIDE
				buffer.writei16(Tris, Off, X0); buffer.writei16(Tris, Off + 2, Y0); buffer.writef32(Tris, Off + 4, IZ0 * InvB)
				buffer.writei16(Tris, Off + 8, X2); buffer.writei16(Tris, Off + 10, Y2); buffer.writef32(Tris, Off + 12, IZ2 * InvB)
				buffer.writei16(Tris, Off + 16, X3); buffer.writei16(Tris, Off + 18, Y3); buffer.writef32(Tris, Off + 20, IZ3 * InvB)
				buffer.writeu32(Tris, Off + 24, PackedColor)
				const BOff = Count * 4 :: number
				buffer.writeu16(Bounds, BOff, MinYB); buffer.writeu16(Bounds, BOff + 2, MaxYB)
				const Cost = math.floor((MaxXB - MinXB + 1) * 0.5 * UNTEX_SPAN_WEIGHT + UNTEX_BASE_COST) :: number
				const SOff, EOff = MinYB * 4, (MaxYB + 1) * 4
				buffer.writei32(RowWorkDiff, SOff, buffer.readi32(RowWorkDiff, SOff) + Cost)
				buffer.writei32(RowWorkDiff, EOff, buffer.readi32(RowWorkDiff, EOff) - Cost)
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
]=]
function RenderEmitHelper.SubmitClippedFace(
	Scratch: RenderMath.ClipScratch, Cam: RenderMath.CameraFrame, Out: StageOutput,
	V0Off: number, V1Off: number, V2Off: number, V3Off: number,
	ScaleU: number, ScaleV: number, PackedColor: number, TextureId: number
)
	const IsUntex = (TextureId == 0) :: boolean
	if (IsUntex and Out.UntexCount >= Out.MaxUntex) or (not IsUntex and Out.TexCount >= Out.MaxTex) then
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
