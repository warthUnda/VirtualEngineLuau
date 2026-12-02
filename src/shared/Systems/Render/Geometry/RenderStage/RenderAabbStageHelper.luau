--!strict
--!native
--!optimize 2

--[=[
	@class RenderAabbStageHelper
	Pure 32-byte axis-aligned (`(0, 0, 0)`) cube geometry stager.
	Operates strictly on `Position` (`12B`) + `Size` (`12B`) + unpacked `Visual`/`Settings` scalars without reading `Direction`.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Libraries --
const RenderConfig =
	require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Configs"):WaitForChild("RenderConfig"))
const RenderMath = require(script.Parent.Parent:WaitForChild("RenderMath"))
const RenderEmitHelper = require(script.Parent:WaitForChild("RenderEmitHelper"))

-- Configs --
const NEAR_CLIP = RenderConfig.RenderNearClip :: number
const FAR_CLIP = RenderConfig.RenderFarClip :: number

-- Tables --
local RenderAabbStageHelper = {}

-- Functions --
-- ============================================================================
-- 1. PURE 32B AABB CUBE GEOMETRY STAGING
-- ============================================================================

--[=[
	Stages an axis-aligned (`IsAabb`) cube directly from `PosBuf` and `SizeBuf` with zero `Direction` buffer reads.

	@param PosBuf buffer -- Contiguous `f32x3` position buffer.
	@param SizeBuf buffer -- Contiguous `f32x3` size buffer.
	@param CompOff number -- Byte offset (`Idx * 12`) into `PosBuf` and `SizeBuf`.
	@param PartR number -- Red channel (`0..255`).
	@param PartG number -- Green channel (`0..255`).
	@param PartB number -- Blue channel (`0..255`).
	@param TextureId number -- Resolved texture ID (`0` for untextured).
	@param TileX number -- X-axis UV repeat count.
	@param TileY number -- Y-axis UV repeat count.
	@param TileZ number -- Z-axis UV repeat count.
	@param Cam RenderMath.CameraFrame -- Active camera projection frame.
	@param Scratch RenderMath.ClipScratch -- Pre-allocated polygon clipping scratch buffers.
	@param Out RenderEmitHelper.StageOutput -- Target triangle output buffers.
	@param FaceMask number? -- Optional 6-bit visible face mask (`0x3F` default).
]=]
function RenderAabbStageHelper.StageAabbCubeEntity(
	PosBuf: buffer,
	SizeBuf: buffer,
	CompOff: number,
	PartR: number,
	PartG: number,
	PartB: number,
	TextureId: number,
	TileX: number,
	TileY: number,
	TileZ: number,
	Cam: RenderMath.CameraFrame,
	Scratch: RenderMath.ClipScratch,
	Out: RenderEmitHelper.StageOutput,
	FaceMask: number?
)
	const ActiveFaceMask = if FaceMask ~= nil then FaceMask else 0x3F :: number
	if ActiveFaceMask == 0 then
		return
	end
	const HX = buffer.readf32(SizeBuf, CompOff) * 0.5 :: number
	const HY = buffer.readf32(SizeBuf, CompOff + 4) * 0.5 :: number
	const HZ = buffer.readf32(SizeBuf, CompOff + 8) * 0.5 :: number
	if HX <= 0 or HY <= 0 or HZ <= 0 then
		return
	end

	const Rel = vector.create(
		buffer.readf32(PosBuf, CompOff) - Cam.Pos.x,
		buffer.readf32(PosBuf, CompOff + 4) - Cam.Pos.y,
		buffer.readf32(PosBuf, CompOff + 8) - Cam.Pos.z
	)
	const CenterZ = vector.dot(Rel, Cam.Look) :: number

	const ColX = Cam.CamColX or vector.create(Cam.Right.x, Cam.Up.x, Cam.Look.x)
	const ColY = Cam.CamColY or vector.create(Cam.Right.y, Cam.Up.y, Cam.Look.y)
	const ColZ = Cam.CamColZ or vector.create(Cam.Right.z, Cam.Up.z, Cam.Look.z)
	const CamR, CamU, CamL = ColX * HX, ColY * HY, -ColZ * HZ
	const AbsExt = vector.abs(CamR) + vector.abs(CamU) + vector.abs(CamL)
	const MaxZ, MinZ = CenterZ + AbsExt.z, CenterZ - AbsExt.z
	if MaxZ < NEAR_CLIP or MinZ > FAR_CLIP then
		return
	end

	const CenterX, CenterY = vector.dot(Rel, Cam.Right), vector.dot(Rel, Cam.Up)
	const ClampedMaxZ = math.max(MaxZ, NEAR_CLIP) :: number
	const ExtX, ExtY = AbsExt.x, AbsExt.y
	const HalfFX = ClampedMaxZ * Cam.GuardBandX :: number
	if CenterX + ExtX < -HalfFX or CenterX - ExtX > HalfFX then
		return
	end
	const HalfFY = ClampedMaxZ * Cam.GuardBandY :: number
	if CenterY + ExtY < -HalfFY or CenterY - ExtY > HalfFY then
		return
	end

	const Focal = Cam.FocalLength :: number
	if MinZ >= NEAR_CLIP then
		const SubPixelLimit = (Cam.SubPixelCull or 0.25) * MinZ :: number
		if ExtX * Focal < SubPixelLimit and ExtY * Focal < SubPixelLimit then
			return
		end
	end

	const LCamX, LCamY, LCamZ = -Rel.x, -Rel.y, Rel.z
	const PosZ = bit32.btest(ActiveFaceMask, 0x01) and (LCamZ > HZ - 1e-3) :: boolean
	const NegZ = bit32.btest(ActiveFaceMask, 0x02) and (not PosZ and LCamZ < -HZ + 1e-3) :: boolean
	const PosY = bit32.btest(ActiveFaceMask, 0x04) and (LCamY > HY - 1e-3) :: boolean
	const NegY = bit32.btest(ActiveFaceMask, 0x08) and (not PosY and LCamY < -HY + 1e-3) :: boolean
	const PosX = bit32.btest(ActiveFaceMask, 0x10) and (LCamX > HX - 1e-3) :: boolean
	const NegX = bit32.btest(ActiveFaceMask, 0x20) and (not PosX and LCamX < -HX + 1e-3) :: boolean
	if not (PosZ or NegZ or PosY or NegY or PosX or NegX) then
		return
	end

	const CamC = vector.create(CenterX, CenterY, CenterZ)
	const CM, CP = CamC - CamR, CamC + CamR
	const CMM, CMP, CPM, CPP = CM - CamU, CM + CamU, CP - CamU, CP + CamU
	const AllInside = (
		MinZ >= NEAR_CLIP
		and MaxZ <= FAR_CLIP
		and (math.abs(CenterX) + ExtX) <= MinZ * Cam.GuardBandX
		and (math.abs(CenterY) + ExtY) <= MinZ * Cam.GuardBandY
	) :: boolean

	if AllInside then
		const HalfW, HalfH = Cam.HalfWidth, Cam.HalfHeight
		const MaxW, MaxH = Cam.Width - 1, Cam.Height - 1
		local X1, Y1, IZ1, X2, Y2, IZ2, X3, Y3, IZ3, X4, Y4, IZ4 = 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
		local X5, Y5, IZ5, X6, Y6, IZ6, X7, Y7, IZ7, X8, Y8, IZ8 = 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0

		if PosZ or NegY or NegX then
			const V1 = CMM + CamL
			IZ1 = 1 / V1.z
			const S1 = IZ1 * Focal
			X1, Y1 = math.floor(V1.x * S1 + HalfW), math.floor(-V1.y * S1 + HalfH)
		end
		if PosZ or NegY or PosX then
			const V2 = CPM + CamL
			IZ2 = 1 / V2.z
			const S2 = IZ2 * Focal
			X2, Y2 = math.floor(V2.x * S2 + HalfW), math.floor(-V2.y * S2 + HalfH)
		end
		if PosZ or PosY or PosX then
			const V3 = CPP + CamL
			IZ3 = 1 / V3.z
			const S3 = IZ3 * Focal
			X3, Y3 = math.floor(V3.x * S3 + HalfW), math.floor(-V3.y * S3 + HalfH)
		end
		if PosZ or PosY or NegX then
			const V4 = CMP + CamL
			IZ4 = 1 / V4.z
			const S4 = IZ4 * Focal
			X4, Y4 = math.floor(V4.x * S4 + HalfW), math.floor(-V4.y * S4 + HalfH)
		end
		if NegZ or NegY or NegX then
			const V5 = CMM - CamL
			IZ5 = 1 / V5.z
			const S5 = IZ5 * Focal
			X5, Y5 = math.floor(V5.x * S5 + HalfW), math.floor(-V5.y * S5 + HalfH)
		end
		if NegZ or NegY or PosX then
			const V6 = CPM - CamL
			IZ6 = 1 / V6.z
			const S6 = IZ6 * Focal
			X6, Y6 = math.floor(V6.x * S6 + HalfW), math.floor(-V6.y * S6 + HalfH)
		end
		if NegZ or PosY or PosX then
			const V7 = CPP - CamL
			IZ7 = 1 / V7.z
			const S7 = IZ7 * Focal
			X7, Y7 = math.floor(V7.x * S7 + HalfW), math.floor(-V7.y * S7 + HalfH)
		end
		if NegZ or PosY or NegX then
			const V8 = CMP - CamL
			IZ8 = 1 / V8.z
			const S8 = IZ8 * Focal
			X8, Y8 = math.floor(V8.x * S8 + HalfW), math.floor(-V8.y * S8 + HalfH)
		end

		if PosZ then
			const Col = RenderEmitHelper.PackIdentityCubeFace(PartR, PartG, PartB, TextureId, 1)
			RenderEmitHelper.EmitProjectedQuad(Out, MaxW, MaxH, X1, Y1, IZ1, X4, Y4, IZ4, X3, Y3, IZ3, X2, Y2, IZ2, TileX, TileY, Col, TextureId)
		elseif NegZ then
			const Col = RenderEmitHelper.PackIdentityCubeFace(PartR, PartG, PartB, TextureId, 2)
			RenderEmitHelper.EmitProjectedQuad(Out, MaxW, MaxH, X5, Y5, IZ5, X6, Y6, IZ6, X7, Y7, IZ7, X8, Y8, IZ8, TileX, TileY, Col, TextureId)
		end
		if PosY then
			const Col = RenderEmitHelper.PackIdentityCubeFace(PartR, PartG, PartB, TextureId, 3)
			RenderEmitHelper.EmitProjectedQuad(Out, MaxW, MaxH, X3, Y3, IZ3, X4, Y4, IZ4, X8, Y8, IZ8, X7, Y7, IZ7, TileX, TileZ, Col, TextureId)
		elseif NegY then
			const Col = RenderEmitHelper.PackIdentityCubeFace(PartR, PartG, PartB, TextureId, 4)
			RenderEmitHelper.EmitProjectedQuad(Out, MaxW, MaxH, X1, Y1, IZ1, X2, Y2, IZ2, X6, Y6, IZ6, X5, Y5, IZ5, TileX, TileZ, Col, TextureId)
		end
		if PosX then
			const Col = RenderEmitHelper.PackIdentityCubeFace(PartR, PartG, PartB, TextureId, 5)
			RenderEmitHelper.EmitProjectedQuad(Out, MaxW, MaxH, X2, Y2, IZ2, X3, Y3, IZ3, X7, Y7, IZ7, X6, Y6, IZ6, TileZ, TileY, Col, TextureId)
		elseif NegX then
			const Col = RenderEmitHelper.PackIdentityCubeFace(PartR, PartG, PartB, TextureId, 6)
			RenderEmitHelper.EmitProjectedQuad(Out, MaxW, MaxH, X1, Y1, IZ1, X5, Y5, IZ5, X8, Y8, IZ8, X4, Y4, IZ4, TileZ, TileY, Col, TextureId)
		end
		return
	end

	const ScreenVerts = Scratch.ScreenVertices
	if PosZ or PosY or NegY or PosX or NegX then
		const V1, V2, V3, V4 = CMM + CamL, CPM + CamL, CPP + CamL, CMP + CamL
		buffer.writef32(ScreenVerts, 0, V1.x); buffer.writef32(ScreenVerts, 4, V1.y); buffer.writef32(ScreenVerts, 8, V1.z)
		buffer.writef32(ScreenVerts, 12, V2.x); buffer.writef32(ScreenVerts, 16, V2.y); buffer.writef32(ScreenVerts, 20, V2.z)
		buffer.writef32(ScreenVerts, 24, V3.x); buffer.writef32(ScreenVerts, 28, V3.y); buffer.writef32(ScreenVerts, 32, V3.z)
		buffer.writef32(ScreenVerts, 36, V4.x); buffer.writef32(ScreenVerts, 40, V4.y); buffer.writef32(ScreenVerts, 44, V4.z)
	end
	if NegZ or PosY or NegY or PosX or NegX then
		const V5, V6, V7, V8 = CMM - CamL, CPM - CamL, CPP - CamL, CMP - CamL
		buffer.writef32(ScreenVerts, 48, V5.x); buffer.writef32(ScreenVerts, 52, V5.y); buffer.writef32(ScreenVerts, 56, V5.z)
		buffer.writef32(ScreenVerts, 60, V6.x); buffer.writef32(ScreenVerts, 64, V6.y); buffer.writef32(ScreenVerts, 68, V6.z)
		buffer.writef32(ScreenVerts, 72, V7.x); buffer.writef32(ScreenVerts, 76, V7.y); buffer.writef32(ScreenVerts, 80, V7.z)
		buffer.writef32(ScreenVerts, 84, V8.x); buffer.writef32(ScreenVerts, 88, V8.y); buffer.writef32(ScreenVerts, 92, V8.z)
	end

	if PosZ then
		const Col = RenderEmitHelper.PackIdentityCubeFace(PartR, PartG, PartB, TextureId, 1)
		RenderEmitHelper.SubmitClippedFace(Scratch, Cam, Out, 0, 36, 24, 12, TileX, TileY, Col, TextureId)
	elseif NegZ then
		const Col = RenderEmitHelper.PackIdentityCubeFace(PartR, PartG, PartB, TextureId, 2)
		RenderEmitHelper.SubmitClippedFace(Scratch, Cam, Out, 48, 60, 72, 84, TileX, TileY, Col, TextureId)
	end
	if PosY then
		const Col = RenderEmitHelper.PackIdentityCubeFace(PartR, PartG, PartB, TextureId, 3)
		RenderEmitHelper.SubmitClippedFace(Scratch, Cam, Out, 24, 36, 84, 72, TileX, TileZ, Col, TextureId)
	elseif NegY then
		const Col = RenderEmitHelper.PackIdentityCubeFace(PartR, PartG, PartB, TextureId, 4)
		RenderEmitHelper.SubmitClippedFace(Scratch, Cam, Out, 0, 12, 60, 48, TileX, TileZ, Col, TextureId)
	end
	if PosX then
		const Col = RenderEmitHelper.PackIdentityCubeFace(PartR, PartG, PartB, TextureId, 5)
		RenderEmitHelper.SubmitClippedFace(Scratch, Cam, Out, 12, 24, 72, 60, TileZ, TileY, Col, TextureId)
	elseif NegX then
		const Col = RenderEmitHelper.PackIdentityCubeFace(PartR, PartG, PartB, TextureId, 6)
		RenderEmitHelper.SubmitClippedFace(Scratch, Cam, Out, 0, 48, 84, 36, TileZ, TileY, Col, TextureId)
	end
end

return RenderAabbStageHelper
