--!strict
--!native
--!optimize 2

--[=[
	@class RenderEmitHelper
	Dual-stream (`32B` untextured / `64B` textured) projected triangle and
	Sutherland-Hodgman clipped polygon emission + RGB directional color packing.
]=]

const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const RenderConfig = require(SharedFolder:WaitForChild("Configs"):WaitForChild("RenderConfig"))
const RenderMath = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Render"):WaitForChild("Core"):WaitForChild("RenderMath"))

const AMBIENT_LIGHT = RenderConfig.AmbientLight :: number
const DIFFUSE_LIGHT = 1 - AMBIENT_LIGHT :: number
const INV_DIFFUSE_LIGHT = 1 / math.max(DIFFUSE_LIGHT, 1e-4) :: number
const MIN_TRIANGLE_AREA = RenderConfig.MinTriangleArea :: number
const UNTEXTURED_STRIDE = (RenderConfig.UntexturedBufferLayoutSize or 32) :: number
const TEXTURED_STRIDE = (RenderConfig.RenderBufferLayoutSize or 64) :: number
const UNTEX_SPAN_WEIGHT = (RenderConfig.UntexturedRowSpanWeight or 1) :: number
const UNTEX_BASE_COST = (RenderConfig.UntexturedRowBaseCost or 22) :: number
const TEX_SPAN_WEIGHT = (RenderConfig.TexturedRowSpanWeight or 2.6) :: number
const TEX_BASE_COST = (RenderConfig.TexturedRowBaseCost or 28) :: number

local AmbR, AmbG, AmbB = AMBIENT_LIGHT, AMBIENT_LIGHT, AMBIENT_LIGHT
local DirR, DirG, DirB = DIFFUSE_LIGHT, DIFFUSE_LIGHT, DIFFUSE_LIGHT

local RenderEmitHelper = {}

function RenderEmitHelper.SetLightColors(AR: number, AG: number, AB: number, DR: number, DG: number, DB: number)
	AmbR, AmbG, AmbB = AR, AG, AB
	DirR, DirG, DirB = DR, DG, DB
end

function RenderEmitHelper.PackLitColor(R: number, G: number, B: number, Illumination: number): number
	const Ndl = math.max(0, (Illumination - AMBIENT_LIGHT) * INV_DIFFUSE_LIGHT) :: number
	return bit32.bor(
		math.clamp(math.floor(R * (AmbR + DirR * Ndl)), 0, 255),
		bit32.lshift(math.clamp(math.floor(G * (AmbG + DirG * Ndl)), 0, 255), 8),
		bit32.lshift(math.clamp(math.floor(B * (AmbB + DirB * Ndl)), 0, 255), 16),
		0xFF000000
	)
end

function RenderEmitHelper.EmitUntexTriangle(
	Out: any, MaxW: number, MaxH: number,
	X0: number, Y0: number, IZ0: number,
	X1: number, Y1: number, IZ1: number,
	X2: number, Y2: number, IZ2: number,
	PackedColor: number
)
	const Area = (X2 - X0) * (Y1 - Y0) - (Y2 - Y0) * (X1 - X0) :: number
	if Area <= MIN_TRIANGLE_AREA then return end
	const MinX, MaxX = math.max(0, math.min(X0, X1, X2)), math.min(MaxW, math.max(X0, X1, X2))
	const MinY, MaxY = math.max(0, math.min(Y0, Y1, Y2)), math.min(MaxH, math.max(Y0, Y1, Y2))
	if MinX > MaxX or MinY > MaxY then return end

	const Count = Out.UntexCount :: number
	if Count >= Out.MaxUntex then return end
	const InvA, Off, Tris = 1 / Area, Count * UNTEXTURED_STRIDE, Out.UntexTris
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

function RenderEmitHelper.EmitTexTriangle(
	Out: any, MaxW: number, MaxH: number,
	X0: number, Y0: number, IZ0: number, U0: number, V0: number,
	X1: number, Y1: number, IZ1: number, U1: number, V1: number,
	X2: number, Y2: number, IZ2: number, U2: number, V2: number,
	PackedColor: number, TextureId: number
)
	const Area = (X2 - X0) * (Y1 - Y0) - (Y2 - Y0) * (X1 - X0) :: number
	if Area <= MIN_TRIANGLE_AREA then return end
	const MinX, MaxX = math.max(0, math.min(X0, X1, X2)), math.min(MaxW, math.max(X0, X1, X2))
	const MinY, MaxY = math.max(0, math.min(Y0, Y1, Y2)), math.min(MaxH, math.max(Y0, Y1, Y2))
	if MinX > MaxX or MinY > MaxY then return end

	const Count = Out.TexCount :: number
	if Count >= Out.MaxTex then return end
	const InvA = 1 / Area :: number
	const SZ0, SZ1, SZ2 = IZ0 * InvA, IZ1 * InvA, IZ2 * InvA
	const Off, Tris = Count * TEXTURED_STRIDE, Out.TexTris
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

function RenderEmitHelper.EmitProjectedQuad(
	Out: any, MaxW: number, MaxH: number,
	X0: number, Y0: number, IZ0: number,
	X1: number, Y1: number, IZ1: number,
	X2: number, Y2: number, IZ2: number,
	X3: number, Y3: number, IZ3: number,
	ScaleU: number, ScaleV: number, PackedColor: number, TextureId: number
)
	if TextureId == 0 then
		RenderEmitHelper.EmitUntexTriangle(Out, MaxW, MaxH, X0, Y0, IZ0, X1, Y1, IZ1, X2, Y2, IZ2, PackedColor)
		RenderEmitHelper.EmitUntexTriangle(Out, MaxW, MaxH, X0, Y0, IZ0, X2, Y2, IZ2, X3, Y3, IZ3, PackedColor)
		return
	end
	RenderEmitHelper.EmitTexTriangle(Out, MaxW, MaxH, X0, Y0, IZ0, 0, ScaleV, X1, Y1, IZ1, 0, 0, X2, Y2, IZ2, ScaleU, 0, PackedColor, TextureId)
	RenderEmitHelper.EmitTexTriangle(Out, MaxW, MaxH, X0, Y0, IZ0, 0, ScaleV, X2, Y2, IZ2, ScaleU, 0, X3, Y3, IZ3, ScaleU, ScaleV, PackedColor, TextureId)
end

function RenderEmitHelper.SubmitClippedFace(
	Scratch: any, Cam: RenderMath.CameraFrame, Out: any,
	V0Off: number, V1Off: number, V2Off: number, V3Off: number,
	ScaleU: number, ScaleV: number, PackedColor: number, TextureId: number
)
	const IsUntex = (TextureId == 0) :: boolean
	if IsUntex and Out.UntexCount >= Out.MaxUntex then return end
	if not IsUntex and Out.TexCount >= Out.MaxTex then return end

	const PolyVertCount = RenderMath.ClipAndProjectFace(Scratch, Cam, V0Off, V1Off, V2Off, V3Off, ScaleU, ScaleV, IsUntex)
	if PolyVertCount < 3 then return end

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
			buffer.readf32(Proj, V1O), buffer.readf32(Proj, V1O + 4), buffer.readf32(Proj, V1O + 8), buffer.readf32(Proj, V1O + 12), buffer.readf32(Proj, V1O + 16),
			buffer.readf32(Proj, V2O), buffer.readf32(Proj, V2O + 4), buffer.readf32(Proj, V2O + 8), buffer.readf32(Proj, V2O + 12), buffer.readf32(Proj, V2O + 16),
			PackedColor, TextureId
		)
	end
end

return RenderEmitHelper
