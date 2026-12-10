--!strict
--!optimize 2

--[=[
	@class RenderShapeStageHelper
	Non-cube procedural mesh geometry stager operating on flat `VertexBuffer` (`12B`)
	and `FaceBuffer` (`40B`) layouts with lazy vertex `1/Z` projection.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Libraries --
const VerticeFile =
	require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Systems"):WaitForChild("Render"):WaitForChild("Geometry"):WaitForChild("Vertice"):WaitForChild("VerticeFile"))
const RenderMath = require(script.Parent.Parent:WaitForChild("RenderMath"))
const RenderEmitHelper = require(script.Parent:WaitForChild("RenderEmitHelper"))

-- Configs --
const FACE_STRIDE = 40 :: number

-- Tables --
local RenderShapeStageHelper = {}

-- Local Functions --
local function ProjectLazyVertex(
	ScreenVerts: buffer,
	ProjVerts: buffer,
	VOff: number,
	Focal: number,
	HalfW: number,
	HalfH: number,
	MaskLo: number,
	MaskHi: number
): (number, number, number, number, number)
	const VIdx = VOff // 12 :: number
	if VIdx < 32 then
		const Bit = bit32.lshift(1, VIdx) :: number
		if bit32.band(MaskLo, Bit) ~= 0 then
			return buffer.readf32(ProjVerts, VOff),
				buffer.readf32(ProjVerts, VOff + 4),
				buffer.readf32(ProjVerts, VOff + 8),
				MaskLo,
				MaskHi
		end
		MaskLo = bit32.bor(MaskLo, Bit)
	elseif VIdx < 64 then
		const Bit = bit32.lshift(1, VIdx - 32) :: number
		if bit32.band(MaskHi, Bit) ~= 0 then
			return buffer.readf32(ProjVerts, VOff),
				buffer.readf32(ProjVerts, VOff + 4),
				buffer.readf32(ProjVerts, VOff + 8),
				MaskLo,
				MaskHi
		end
		MaskHi = bit32.bor(MaskHi, Bit)
	end

	const IZ = 1 / buffer.readf32(ScreenVerts, VOff + 8) :: number
	const Scale = IZ * Focal :: number
	const PX = math.floor(buffer.readf32(ScreenVerts, VOff) * Scale + HalfW) :: number
	const PY = math.floor(-buffer.readf32(ScreenVerts, VOff + 4) * Scale + HalfH) :: number
	buffer.writef32(ProjVerts, VOff, PX)
	buffer.writef32(ProjVerts, VOff + 4, PY)
	buffer.writef32(ProjVerts, VOff + 8, IZ)
	return PX, PY, IZ, MaskLo, MaskHi
end

-- Functions --
-- ============================================================================
-- 1. SHAPE ENTITY STAGING
-- ============================================================================

--[=[
	Stages a non-cube entity from flat `VertexBuffer` (`12B`) and `FaceBuffer` (`40B`) with lazy vertex `1/Z` projection.

	@param ShapeMesh VerticeFile.ShapeMesh -- Target procedural shape mesh descriptor.
	@param PosBuf buffer -- Position component buffer (`12B` stride).
	@param SizeBuf buffer -- Size component buffer (`12B` stride).
	@param DirBuf buffer -- Direction component buffer (`36B` stride).
	@param CompOff number -- Byte offset into `PosBuf` and `SizeBuf`.
	@param DirOff number -- Byte offset into `DirBuf`.
	@param PartR number -- Base red channel (`0..255`).
	@param PartG number -- Base green channel (`0..255`).
	@param PartB number -- Base blue channel (`0..255`).
	@param TextureId number -- Active texture ID (`0` = untextured).
	@param TileX number -- UV repeat count along local X.
	@param TileY number -- UV repeat count along local Y.
	@param TileZ number -- UV repeat count along local Z.
	@param Cam RenderMath.CameraFrame -- Active camera frame.
	@param SunVec vector -- Normalized world-space sun direction.
	@param Scratch RenderMath.ClipScratch -- Clip/projection scratch buffers.
	@param ProjShapeVerts buffer -- Reusable projected vertex cache buffer.
	@param Out RenderEmitHelper.StageOutput -- Target triangle output buffers.
	@param IsAabb boolean? -- Optional fast-path flag skipping `DirBuf` reads.
]=]
function RenderShapeStageHelper.StageShapeEntity(
	ShapeMesh: VerticeFile.ShapeMesh,
	PosBuf: buffer,
	SizeBuf: buffer,
	DirBuf: buffer,
	CompOff: number,
	DirOff: number,
	PartR: number,
	PartG: number,
	PartB: number,
	TextureId: number,
	TileX: number,
	TileY: number,
	TileZ: number,
	Cam: RenderMath.CameraFrame,
	SunVec: vector,
	Scratch: RenderMath.ClipScratch,
	ProjShapeVerts: buffer,
	Out: RenderEmitHelper.StageOutput,
	IsAabb: boolean?
)
	const ScreenVerts = Scratch.ScreenVertices :: buffer
	const IsVisible, LocalCam, HalfSize, LocalSun, AllInside = RenderMath.TransformShapeVertexBuffer(
		PosBuf, DirBuf, SizeBuf, CompOff, DirOff,
		ShapeMesh.VertexBuffer, ShapeMesh.VertexCount, ScreenVerts, Cam, SunVec, IsAabb
	)
	if not IsVisible then
		return
	end

	const IsTrulyUniform = (
		math.abs(HalfSize.x - HalfSize.y) < 1e-4 and math.abs(HalfSize.y - HalfSize.z) < 1e-4
	) :: boolean
	const IsAxisAligned = ShapeMesh.IsAxisAligned :: boolean
	const IsUniform = (IsAxisAligned or IsTrulyUniform) :: boolean
	const HasPositiveAxes = (HalfSize.x > 1e-4 and HalfSize.y > 1e-4 and HalfSize.z > 1e-4) :: boolean
	const InvHalfSize = if not IsUniform
		then vector.create(
			if HalfSize.x > 1e-4 then 1 / HalfSize.x else 1,
			if HalfSize.y > 1e-4 then 1 / HalfSize.y else 1,
			if HalfSize.z > 1e-4 then 1 / HalfSize.z else 1
		)
		else vector.zero
	const ScaledLocalCam = if not IsUniform and HasPositiveAxes then LocalCam * InvHalfSize else LocalCam

	const FaceBuf = ShapeMesh.FaceBuffer
	const FaceEnd = (ShapeMesh.FaceCount - 1) * FACE_STRIDE :: number
	const Focal, HalfW, HalfH = Cam.FocalLength, Cam.HalfWidth, Cam.HalfHeight
	const MaxW, MaxH = Cam.Width - 1, Cam.Height - 1
	local MaskLo, MaskHi = 0, 0

	for FOff = 0, FaceEnd, FACE_STRIDE do
		const FaceNormal = vector.create(
			buffer.readf32(FaceBuf, FOff + 8),
			buffer.readf32(FaceBuf, FOff + 12),
			buffer.readf32(FaceBuf, FOff + 16)
		)
		const PlaneDist = buffer.readf32(FaceBuf, FOff + 32) :: number
		local FaceVisible: boolean
		if IsTrulyUniform then
			FaceVisible = vector.dot(LocalCam, FaceNormal) > PlaneDist * HalfSize.x - 1e-3
		elseif IsAxisAligned then
			if PlaneDist == 0 then
				FaceVisible = vector.dot(LocalCam, FaceNormal) > -1e-3
			else
				const Pt = vector.create(
					buffer.readf32(FaceBuf, FOff + 20),
					buffer.readf32(FaceBuf, FOff + 24),
					buffer.readf32(FaceBuf, FOff + 28)
				)
				FaceVisible = vector.dot(LocalCam - Pt * HalfSize, FaceNormal) > -1e-3
			end
		elseif HasPositiveAxes then
			FaceVisible = vector.dot(ScaledLocalCam, FaceNormal) > PlaneDist - 1e-3
		else
			const Pt = vector.create(
				buffer.readf32(FaceBuf, FOff + 20),
				buffer.readf32(FaceBuf, FOff + 24),
				buffer.readf32(FaceBuf, FOff + 28)
			)
			FaceVisible = vector.dot(LocalCam - Pt * HalfSize, FaceNormal * InvHalfSize) > -1e-3
		end
		if not FaceVisible then
			continue
		end

		const UnitNormal = if IsUniform then FaceNormal else vector.normalize(FaceNormal * InvHalfSize)
		const PackedColor =
			RenderEmitHelper.PackLitColorFromNdl(PartR, PartG, PartB, vector.dot(UnitNormal, LocalSun))
		const UAxis, VAxis = buffer.readu8(FaceBuf, FOff + 36), buffer.readu8(FaceBuf, FOff + 37)
		const ScaleU = if UAxis == 1 then TileX elseif UAxis == 2 then TileY else TileZ :: number
		const ScaleV = if VAxis == 1 then TileX elseif VAxis == 2 then TileY else TileZ :: number

		local O0 = buffer.readi16(FaceBuf, FOff) :: number
		local O1 = buffer.readi16(FaceBuf, FOff + 2) :: number
		local O2 = buffer.readi16(FaceBuf, FOff + 4) :: number
		local O3 = buffer.readi16(FaceBuf, FOff + 6) :: number
		if O3 >= 0 then
			O1, O3 = O3, O1
		else
			O1, O2 = O2, O1
		end

		if AllInside then
			local X0, Y0, IZ0, X1, Y1, IZ1, X2, Y2, IZ2 = 0, 0, 0, 0, 0, 0, 0, 0, 0
			X0, Y0, IZ0, MaskLo, MaskHi =
				ProjectLazyVertex(ScreenVerts, ProjShapeVerts, O0, Focal, HalfW, HalfH, MaskLo, MaskHi)
			X1, Y1, IZ1, MaskLo, MaskHi =
				ProjectLazyVertex(ScreenVerts, ProjShapeVerts, O1, Focal, HalfW, HalfH, MaskLo, MaskHi)
			X2, Y2, IZ2, MaskLo, MaskHi =
				ProjectLazyVertex(ScreenVerts, ProjShapeVerts, O2, Focal, HalfW, HalfH, MaskLo, MaskHi)
			if O3 >= 0 then
				local X3, Y3, IZ3 = 0, 0, 0
				X3, Y3, IZ3, MaskLo, MaskHi =
					ProjectLazyVertex(ScreenVerts, ProjShapeVerts, O3, Focal, HalfW, HalfH, MaskLo, MaskHi)
				RenderEmitHelper.EmitProjectedQuad(
					Out, MaxW, MaxH, X0, Y0, IZ0, X1, Y1, IZ1, X2, Y2, IZ2, X3, Y3, IZ3,
					ScaleU, ScaleV, PackedColor, TextureId
				)
			elseif TextureId == 0 then
				RenderEmitHelper.EmitUntexTriangle(Out, MaxW, MaxH, X0, Y0, IZ0, X1, Y1, IZ1, X2, Y2, IZ2, PackedColor)
			else
				RenderEmitHelper.EmitTexTriangle(
					Out, MaxW, MaxH, X0, Y0, IZ0, 0, ScaleV, X1, Y1, IZ1, 0, 0, X2, Y2, IZ2, ScaleU, ScaleV, PackedColor, TextureId
				)
			end
		else
			RenderEmitHelper.SubmitClippedFace(Scratch, Cam, Out, O0, O1, O2, O3, ScaleU, ScaleV, PackedColor, TextureId)
		end
	end
end

return RenderShapeStageHelper
