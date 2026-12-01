--!strict
--!native
--!optimize 2

--[=[
	Specialized fast-path staging for oriented and axis-aligned Cube entities (`ShapeId = 0`).
	Evaluates visible face axes prior to projection so hidden back corners avoid `1 / Z` divides.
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
local RenderCubeStageHelper = {}

-- Functions --

-- ============================================================================
-- 1. CUBE ENTITY STAGING
-- ============================================================================

--[=[
	Transforms, frustum-tests, backface-culls, lights, and emits a Cube entity (`ShapeId = 0`).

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
	@param Scratch any -- Stage clip/projection scratch buffers.
	@param Out any -- Stage triangle output buffers.
	@param _Cb any? -- Optional legacy callback table kept for signature compatibility.
]=]
function RenderCubeStageHelper.StageCubeEntity(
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
	Out: RenderEmitHelper.StageOutput,
	_Cb: any?
)
	const HX = buffer.readf32(SizeBuf, CompOff) * 0.5 :: number
	const HY = buffer.readf32(SizeBuf, CompOff + 4) * 0.5 :: number
	const HZ = buffer.readf32(SizeBuf, CompOff + 8) * 0.5 :: number
	if HX <= 0 or HY <= 0 or HZ <= 0 then
		return
	end

	const PartPos =
		vector.create(buffer.readf32(PosBuf, CompOff), buffer.readf32(PosBuf, CompOff + 4), buffer.readf32(PosBuf, CompOff + 8))
	const Rel = PartPos - Cam.Pos
	const CenterZ = vector.dot(Rel, Cam.Look) :: number

	const RightXVal = buffer.readf32(DirBuf, DirOff) :: number
	const UpYVal = buffer.readf32(DirBuf, DirOff + 16) :: number
	const LookZVal = buffer.readf32(DirBuf, DirOff + 32) :: number
	const IsIdentityAxis = (RightXVal == 1 and UpYVal == 1 and LookZVal == -1 and Cam.CamColX ~= nil) :: boolean

	local CamR: vector, CamU: vector, CamL: vector
	local MaxZ: number, MinZ: number
	local LCamX: number, LCamY: number, LCamZ: number
	local SunX, SunY, SunZ = 0 :: number, 0 :: number, 0 :: number
	local CenterX: number, CenterY: number
	local AbsExt: vector

	if IsIdentityAxis then
		const ColX = Cam.CamColX :: vector
		const ColY = Cam.CamColY :: vector
		const ColZ = Cam.CamColZ :: vector
		CamR, CamU, CamL = ColX * HX, ColY * HY, -ColZ * HZ
		AbsExt = vector.abs(CamR) + vector.abs(CamU) + vector.abs(CamL)
		MaxZ, MinZ = CenterZ + AbsExt.z, CenterZ - AbsExt.z
		if MaxZ < NEAR_CLIP or MinZ > FAR_CLIP then
			return
		end
		CenterX, CenterY = vector.dot(Rel, Cam.Right), vector.dot(Rel, Cam.Up)
		LCamX, LCamY, LCamZ = -Rel.x, -Rel.y, Rel.z
	else
		const RightA = vector.create(RightXVal, buffer.readf32(DirBuf, DirOff + 4), buffer.readf32(DirBuf, DirOff + 8))
		const UpA = vector.create(buffer.readf32(DirBuf, DirOff + 12), UpYVal, buffer.readf32(DirBuf, DirOff + 20))
		const LookA = vector.create(buffer.readf32(DirBuf, DirOff + 24), buffer.readf32(DirBuf, DirOff + 28), LookZVal)
		const WR, WU, WL = RightA * HX, UpA * HY, LookA * HZ
		const RZ, UZ, LZ = vector.dot(WR, Cam.Look), vector.dot(WU, Cam.Look), vector.dot(WL, Cam.Look)
		const ExtZ = math.abs(RZ) + math.abs(UZ) + math.abs(LZ) :: number
		MaxZ, MinZ = CenterZ + ExtZ, CenterZ - ExtZ
		if MaxZ < NEAR_CLIP or MinZ > FAR_CLIP then
			return
		end
		CenterX, CenterY = vector.dot(Rel, Cam.Right), vector.dot(Rel, Cam.Up)
		CamR = vector.create(vector.dot(WR, Cam.Right), vector.dot(WR, Cam.Up), RZ)
		CamU = vector.create(vector.dot(WU, Cam.Right), vector.dot(WU, Cam.Up), UZ)
		CamL = vector.create(vector.dot(WL, Cam.Right), vector.dot(WL, Cam.Up), LZ)
		AbsExt = vector.abs(CamR) + vector.abs(CamU) + vector.abs(CamL)
		LCamX, LCamY, LCamZ = -vector.dot(Rel, RightA), -vector.dot(Rel, UpA), -vector.dot(Rel, LookA)
		SunX, SunY, SunZ = vector.dot(RightA, SunVec), vector.dot(UpA, SunVec), vector.dot(LookA, SunVec)
	end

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
		const SubPixelLimit = 0.25 * MinZ :: number
		if ExtX * Focal < SubPixelLimit and ExtY * Focal < SubPixelLimit then
			return
		end
	end

	const PosZ = (LCamZ > HZ - 1e-3) :: boolean
	const NegZ = (not PosZ and LCamZ < -HZ + 1e-3) :: boolean
	const PosY = (LCamY > HY - 1e-3) :: boolean
	const NegY = (not PosY and LCamY < -HY + 1e-3) :: boolean
	const PosX = (LCamX > HX - 1e-3) :: boolean
	const NegX = (not PosX and LCamX < -HX + 1e-3) :: boolean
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
		local X1, Y1, IZ1 = 0, 0, 0
		local X2, Y2, IZ2 = 0, 0, 0
		local X3, Y3, IZ3 = 0, 0, 0
		local X4, Y4, IZ4 = 0, 0, 0
		local X5, Y5, IZ5 = 0, 0, 0
		local X6, Y6, IZ6 = 0, 0, 0
		local X7, Y7, IZ7 = 0, 0, 0
		local X8, Y8, IZ8 = 0, 0, 0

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
			const Col = if IsIdentityAxis then RenderEmitHelper.PackIdentityCubeFace(PartR, PartG, PartB, TextureId, 1) else RenderEmitHelper.PackLitColorFromNdl(PartR, PartG, PartB, SunZ)
			RenderEmitHelper.EmitProjectedQuad(Out, MaxW, MaxH, X1, Y1, IZ1, X4, Y4, IZ4, X3, Y3, IZ3, X2, Y2, IZ2, TileX, TileY, Col, TextureId)
		elseif NegZ then
			const Col = if IsIdentityAxis then RenderEmitHelper.PackIdentityCubeFace(PartR, PartG, PartB, TextureId, 2) else RenderEmitHelper.PackLitColorFromNdl(PartR, PartG, PartB, -SunZ)
			RenderEmitHelper.EmitProjectedQuad(Out, MaxW, MaxH, X5, Y5, IZ5, X6, Y6, IZ6, X7, Y7, IZ7, X8, Y8, IZ8, TileX, TileY, Col, TextureId)
		end
		if PosY then
			const Col = if IsIdentityAxis then RenderEmitHelper.PackIdentityCubeFace(PartR, PartG, PartB, TextureId, 3) else RenderEmitHelper.PackLitColorFromNdl(PartR, PartG, PartB, SunY)
			RenderEmitHelper.EmitProjectedQuad(Out, MaxW, MaxH, X3, Y3, IZ3, X4, Y4, IZ4, X8, Y8, IZ8, X7, Y7, IZ7, TileX, TileZ, Col, TextureId)
		elseif NegY then
			const Col = if IsIdentityAxis then RenderEmitHelper.PackIdentityCubeFace(PartR, PartG, PartB, TextureId, 4) else RenderEmitHelper.PackLitColorFromNdl(PartR, PartG, PartB, -SunY)
			RenderEmitHelper.EmitProjectedQuad(Out, MaxW, MaxH, X1, Y1, IZ1, X2, Y2, IZ2, X6, Y6, IZ6, X5, Y5, IZ5, TileX, TileZ, Col, TextureId)
		end
		if PosX then
			const Col = if IsIdentityAxis then RenderEmitHelper.PackIdentityCubeFace(PartR, PartG, PartB, TextureId, 5) else RenderEmitHelper.PackLitColorFromNdl(PartR, PartG, PartB, SunX)
			RenderEmitHelper.EmitProjectedQuad(Out, MaxW, MaxH, X2, Y2, IZ2, X3, Y3, IZ3, X7, Y7, IZ7, X6, Y6, IZ6, TileZ, TileY, Col, TextureId)
		elseif NegX then
			const Col = if IsIdentityAxis then RenderEmitHelper.PackIdentityCubeFace(PartR, PartG, PartB, TextureId, 6) else RenderEmitHelper.PackLitColorFromNdl(PartR, PartG, PartB, -SunX)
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
		const Col = if IsIdentityAxis then RenderEmitHelper.PackIdentityCubeFace(PartR, PartG, PartB, TextureId, 1) else RenderEmitHelper.PackLitColorFromNdl(PartR, PartG, PartB, SunZ)
		RenderEmitHelper.SubmitClippedFace(Scratch, Cam, Out, 0, 36, 24, 12, TileX, TileY, Col, TextureId)
	elseif NegZ then
		const Col = if IsIdentityAxis then RenderEmitHelper.PackIdentityCubeFace(PartR, PartG, PartB, TextureId, 2) else RenderEmitHelper.PackLitColorFromNdl(PartR, PartG, PartB, -SunZ)
		RenderEmitHelper.SubmitClippedFace(Scratch, Cam, Out, 48, 60, 72, 84, TileX, TileY, Col, TextureId)
	end
	if PosY then
		const Col = if IsIdentityAxis then RenderEmitHelper.PackIdentityCubeFace(PartR, PartG, PartB, TextureId, 3) else RenderEmitHelper.PackLitColorFromNdl(PartR, PartG, PartB, SunY)
		RenderEmitHelper.SubmitClippedFace(Scratch, Cam, Out, 24, 36, 84, 72, TileX, TileZ, Col, TextureId)
	elseif NegY then
		const Col = if IsIdentityAxis then RenderEmitHelper.PackIdentityCubeFace(PartR, PartG, PartB, TextureId, 4) else RenderEmitHelper.PackLitColorFromNdl(PartR, PartG, PartB, -SunY)
		RenderEmitHelper.SubmitClippedFace(Scratch, Cam, Out, 0, 12, 60, 48, TileX, TileZ, Col, TextureId)
	end
	if PosX then
		const Col = if IsIdentityAxis then RenderEmitHelper.PackIdentityCubeFace(PartR, PartG, PartB, TextureId, 5) else RenderEmitHelper.PackLitColorFromNdl(PartR, PartG, PartB, SunX)
		RenderEmitHelper.SubmitClippedFace(Scratch, Cam, Out, 12, 24, 72, 60, TileZ, TileY, Col, TextureId)
	elseif NegX then
		const Col = if IsIdentityAxis then RenderEmitHelper.PackIdentityCubeFace(PartR, PartG, PartB, TextureId, 6) else RenderEmitHelper.PackLitColorFromNdl(PartR, PartG, PartB, -SunX)
		RenderEmitHelper.SubmitClippedFace(Scratch, Cam, Out, 0, 48, 84, 36, TileZ, TileY, Col, TextureId)
	end
end

return RenderCubeStageHelper
