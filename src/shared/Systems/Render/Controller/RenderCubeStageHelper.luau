--!strict
--!native
--!optimize 2

--[=[
	@class RenderCubeStageHelper
	Specialized cube front-end geometry staging with identity-axis (`Right=(1,0,0),
	Up=(0,1,0), Look=(0,0,-1)`) basis bypass, sub-pixel culling, and Night RGB lighting.
]=]

const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

const RenderConfig =
	require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Configs"):WaitForChild("RenderConfig"))
const RenderMath = require(script.Parent.Parent:WaitForChild("Core"):WaitForChild("RenderMath"))

const AMBIENT_LIGHT = RenderConfig.AmbientLight :: number
const DIFFUSE_LIGHT = 1 - AMBIENT_LIGHT :: number
const NEAR_CLIP = RenderConfig.RenderNearClip :: number
const FAR_CLIP = RenderConfig.RenderFarClip :: number

type CubeCallbacks = {
	PackLitColor: (R: number, G: number, B: number, Illumination: number) -> number,
	EmitProjectedQuad: (
		Out: any, MaxW: number, MaxH: number,
		X0: number, Y0: number, IZ0: number,
		X1: number, Y1: number, IZ1: number,
		X2: number, Y2: number, IZ2: number,
		X3: number, Y3: number, IZ3: number,
		ScaleU: number, ScaleV: number, PackedColor: number, TextureId: number
	) -> (),
	SubmitClippedFace: (
		Scratch: any, Cam: RenderMath.CameraFrame, Out: any,
		V0Off: number, V1Off: number, V2Off: number, V3Off: number,
		ScaleU: number, ScaleV: number, PackedColor: number, TextureId: number
	) -> (),
}

local RenderCubeStageHelper = {}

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
	Scratch: any,
	Out: any,
	Cb: CubeCallbacks
)
	const HX, HY, HZ = buffer.readf32(SizeBuf, CompOff) * 0.5, buffer.readf32(SizeBuf, CompOff + 4) * 0.5, buffer.readf32(SizeBuf, CompOff + 8) * 0.5
	if HX <= 0 or HY <= 0 or HZ <= 0 then
		return
	end
	const PartPos = vector.create(buffer.readf32(PosBuf, CompOff), buffer.readf32(PosBuf, CompOff + 4), buffer.readf32(PosBuf, CompOff + 8))
	const Rel = PartPos - Cam.Pos
	const CenterZ = vector.dot(Rel, Cam.Look) :: number

	const RightXVal = buffer.readf32(DirBuf, DirOff) :: number
	const UpYVal = buffer.readf32(DirBuf, DirOff + 16) :: number
	const LookZVal = buffer.readf32(DirBuf, DirOff + 32) :: number
	const IsIdentityAxis = (RightXVal == 1 and UpYVal == 1 and LookZVal == -1 and Cam.CamColX ~= nil) :: boolean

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
		SunX, SunY, SunZ = SunVec.x, SunVec.y, -SunVec.z
	else
		const RightA = vector.create(RightXVal, buffer.readf32(DirBuf, DirOff + 4), buffer.readf32(DirBuf, DirOff + 8))
		const UpA = vector.create(buffer.readf32(DirBuf, DirOff + 12), UpYVal, buffer.readf32(DirBuf, DirOff + 20))
		const LookA = vector.create(buffer.readf32(DirBuf, DirOff + 24), buffer.readf32(DirBuf, DirOff + 28), LookZVal)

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
		SunX, SunY, SunZ = vector.dot(RightA, SunVec), vector.dot(UpA, SunVec), vector.dot(LookA, SunVec)
	end

	const ClampedMaxZ = math.max(MaxZ, NEAR_CLIP) :: number
	const ExtX = math.abs(CamR.x) + math.abs(CamU.x) + math.abs(CamL.x) :: number
	const HalfFX = ClampedMaxZ * Cam.GuardBandX :: number
	if CenterX + ExtX < -HalfFX or CenterX - ExtX > HalfFX then return end
	const ExtY = math.abs(CamR.y) + math.abs(CamU.y) + math.abs(CamL.y) :: number
	const HalfFY = ClampedMaxZ * Cam.GuardBandY :: number
	if CenterY + ExtY < -HalfFY or CenterY - ExtY > HalfFY then return end

	const Focal = Cam.FocalLength :: number
	if MinZ >= NEAR_CLIP then
		const SubPixelLimit = 0.25 * MinZ :: number
		if ExtX * Focal < SubPixelLimit and ExtY * Focal < SubPixelLimit then
			return
		end
	end

	const CamC = vector.create(CenterX, CenterY, CenterZ)
	const CM, CP = CamC - CamR, CamC + CamR
	const CMM, CMP, CPM, CPP = CM - CamU, CM + CamU, CP - CamU, CP + CamU
	const V1, V2, V3, V4 = CMM + CamL, CPM + CamL, CPP + CamL, CMP + CamL
	const V5, V6, V7, V8 = CMM - CamL, CPM - CamL, CPP - CamL, CMP - CamL

	const PackLitColor = Cb.PackLitColor
	const AllInside = (
		MinZ >= NEAR_CLIP and MaxZ <= FAR_CLIP
		and (math.abs(CenterX) + ExtX) <= MinZ * Cam.GuardBandX
		and (math.abs(CenterY) + ExtY) <= MinZ * Cam.GuardBandY
	) :: boolean

	if AllInside then
		const EmitQuad = Cb.EmitProjectedQuad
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
			EmitQuad(Out, MaxW, MaxH, X1, Y1, IZ1, X4, Y4, IZ4, X3, Y3, IZ3, X2, Y2, IZ2, TileX, TileY, PackLitColor(PartR, PartG, PartB, AMBIENT_LIGHT + DIFFUSE_LIGHT * math.max(0, SunZ)), TextureId)
		elseif LCamZ < -HZ + 1e-3 then
			EmitQuad(Out, MaxW, MaxH, X5, Y5, IZ5, X6, Y6, IZ6, X7, Y7, IZ7, X8, Y8, IZ8, TileX, TileY, PackLitColor(PartR, PartG, PartB, AMBIENT_LIGHT + DIFFUSE_LIGHT * math.max(0, -SunZ)), TextureId)
		end
		if LCamY > HY - 1e-3 then
			EmitQuad(Out, MaxW, MaxH, X3, Y3, IZ3, X4, Y4, IZ4, X8, Y8, IZ8, X7, Y7, IZ7, TileX, TileZ, PackLitColor(PartR, PartG, PartB, AMBIENT_LIGHT + DIFFUSE_LIGHT * math.max(0, SunY)), TextureId)
		elseif LCamY < -HY + 1e-3 then
			EmitQuad(Out, MaxW, MaxH, X1, Y1, IZ1, X2, Y2, IZ2, X6, Y6, IZ6, X5, Y5, IZ5, TileX, TileZ, PackLitColor(PartR, PartG, PartB, AMBIENT_LIGHT + DIFFUSE_LIGHT * math.max(0, -SunY)), TextureId)
		end
		if LCamX > HX - 1e-3 then
			EmitQuad(Out, MaxW, MaxH, X2, Y2, IZ2, X3, Y3, IZ3, X7, Y7, IZ7, X6, Y6, IZ6, TileZ, TileY, PackLitColor(PartR, PartG, PartB, AMBIENT_LIGHT + DIFFUSE_LIGHT * math.max(0, SunX)), TextureId)
		elseif LCamX < -HX + 1e-3 then
			EmitQuad(Out, MaxW, MaxH, X1, Y1, IZ1, X5, Y5, IZ5, X8, Y8, IZ8, X4, Y4, IZ4, TileZ, TileY, PackLitColor(PartR, PartG, PartB, AMBIENT_LIGHT + DIFFUSE_LIGHT * math.max(0, -SunX)), TextureId)
		end
		return
	end

	const SubmitFace = Cb.SubmitClippedFace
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
		SubmitFace(Scratch, Cam, Out, 0, 36, 24, 12, TileX, TileY, PackLitColor(PartR, PartG, PartB, AMBIENT_LIGHT + DIFFUSE_LIGHT * math.max(0, SunZ)), TextureId)
	elseif LCamZ < -HZ + 1e-3 then
		SubmitFace(Scratch, Cam, Out, 48, 60, 72, 84, TileX, TileY, PackLitColor(PartR, PartG, PartB, AMBIENT_LIGHT + DIFFUSE_LIGHT * math.max(0, -SunZ)), TextureId)
	end
	if LCamY > HY - 1e-3 then
		SubmitFace(Scratch, Cam, Out, 24, 36, 84, 72, TileX, TileZ, PackLitColor(PartR, PartG, PartB, AMBIENT_LIGHT + DIFFUSE_LIGHT * math.max(0, SunY)), TextureId)
	elseif LCamY < -HY + 1e-3 then
		SubmitFace(Scratch, Cam, Out, 0, 12, 60, 48, TileX, TileZ, PackLitColor(PartR, PartG, PartB, AMBIENT_LIGHT + DIFFUSE_LIGHT * math.max(0, -SunY)), TextureId)
	end
	if LCamX > HX - 1e-3 then
		SubmitFace(Scratch, Cam, Out, 12, 24, 72, 60, TileZ, TileY, PackLitColor(PartR, PartG, PartB, AMBIENT_LIGHT + DIFFUSE_LIGHT * math.max(0, SunX)), TextureId)
	elseif LCamX < -HX + 1e-3 then
		SubmitFace(Scratch, Cam, Out, 0, 48, 84, 36, TileZ, TileY, PackLitColor(PartR, PartG, PartB, AMBIENT_LIGHT + DIFFUSE_LIGHT * math.max(0, -SunX)), TextureId)
	end
end

return RenderCubeStageHelper
