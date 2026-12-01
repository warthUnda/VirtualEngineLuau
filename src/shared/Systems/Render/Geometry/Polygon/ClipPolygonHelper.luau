--!strict
--!native
--!optimize 2

--[=[
	@class ClipPolygonHelper
	Orchestrates guard-band frustum polygon clipping (via `PolygonMath`) and screen-space projection.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Libraries --
const RenderConfig =
	require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Configs"):WaitForChild("RenderConfig"))
const PolygonMath = require(script.Parent:WaitForChild("PolygonMath"))

-- Configs --
const NEAR_CLIP = RenderConfig.RenderNearClip :: number
const FAR_CLIP = RenderConfig.RenderFarClip :: number

export type CameraFrameLike = {
	FocalLength: number,
	GuardBandX: number,
	GuardBandY: number,
	HalfWidth: number,
	HalfHeight: number,
}

export type ClipScratch = {
	ScreenVertices: buffer,
	ProjectedVertices: buffer,
	ClipBufferA: buffer,
	ClipBufferB: buffer,
}

-- Tables --
local ClipPolygonHelper = {}

-- Local Functions --
local function writeProjectedVertex(
	OutBuf: buffer, Offset: number,
	X: number, Y: number, InvZ: number, U: number, V: number,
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
	OutBuf: buffer, Offset: number,
	X: number, Y: number, InvZ: number,
	FocalLength: number, HalfW: number, HalfH: number
)
	const Scale = InvZ * FocalLength :: number
	buffer.writef32(OutBuf, Offset, math.floor(X * Scale + HalfW))
	buffer.writef32(OutBuf, Offset + 4, math.floor(-Y * Scale + HalfH))
	buffer.writef32(OutBuf, Offset + 8, InvZ)
end

-- Functions --
-- ============================================================================
-- 1. CLIPPING & PROJECTION ENTRYPOINT
-- ============================================================================

--[=[
	Tests frustum outcodes, clips against active guard-band planes via `PolygonMath`,
	and projects surviving vertices into `Scratch.ProjectedVertices`.
]=]
function ClipPolygonHelper.ClipAndProjectFace(
	Scratch: ClipScratch,
	Cam: CameraFrameLike,
	V0Off: number, V1Off: number, V2Off: number, V3Off: number,
	ScaleU: number, ScaleV: number,
	SkipUV: boolean?
): number
	const CamVerts, ProjVerts, ClipA, ClipB = Scratch.ScreenVertices, Scratch.ProjectedVertices, Scratch.ClipBufferA, Scratch.ClipBufferB
	const Focal, GuardX, GuardY, HalfW, HalfH = Cam.FocalLength, Cam.GuardBandX, Cam.GuardBandY, Cam.HalfWidth, Cam.HalfHeight
	const IsQuad = (V3Off >= 0) :: boolean
	const NoUV = (SkipUV == true) :: boolean

	const X0, Y0, Z0 = buffer.readf32(CamVerts, V0Off), buffer.readf32(CamVerts, V0Off + 4), buffer.readf32(CamVerts, V0Off + 8)
	const X1, Y1, Z1 = buffer.readf32(CamVerts, V1Off), buffer.readf32(CamVerts, V1Off + 4), buffer.readf32(CamVerts, V1Off + 8)
	const X2, Y2, Z2 = buffer.readf32(CamVerts, V2Off), buffer.readf32(CamVerts, V2Off + 4), buffer.readf32(CamVerts, V2Off + 8)

	const C0, C1, C2 =
		PolygonMath.ComputeOutcode(X0, Y0, Z0, GuardX, GuardY),
		PolygonMath.ComputeOutcode(X1, Y1, Z1, GuardX, GuardY),
		PolygonMath.ComputeOutcode(X2, Y2, Z2, GuardX, GuardY)
	local AndMask, UnionMask = bit32.band(C0, C1, C2), bit32.bor(C0, C1, C2)
	local X3, Y3, Z3 = 0, 0, 0
	if IsQuad then
		X3, Y3, Z3 = buffer.readf32(CamVerts, V3Off), buffer.readf32(CamVerts, V3Off + 4), buffer.readf32(CamVerts, V3Off + 8)
		const C3 = PolygonMath.ComputeOutcode(X3, Y3, Z3, GuardX, GuardY)
		AndMask, UnionMask = bit32.band(AndMask, C3), bit32.bor(UnionMask, C3)
	end
	if AndMask ~= 0 then return 0 end

	if NoUV then
		if UnionMask == 0 then
			writeProjectedPosOnly(ProjVerts, 0, X0, Y0, 1 / Z0, Focal, HalfW, HalfH)
			writeProjectedPosOnly(ProjVerts, 24, X1, Y1, 1 / Z1, Focal, HalfW, HalfH)
			writeProjectedPosOnly(ProjVerts, 48, X2, Y2, 1 / Z2, Focal, HalfW, HalfH)
			if IsQuad then writeProjectedPosOnly(ProjVerts, 72, X3, Y3, 1 / Z3, Focal, HalfW, HalfH); return 4 end
			return 3
		end
		buffer.writef32(ClipA, 0, X0); buffer.writef32(ClipA, 4, Y0); buffer.writef32(ClipA, 8, Z0)
		buffer.writef32(ClipA, 12, X1); buffer.writef32(ClipA, 16, Y1); buffer.writef32(ClipA, 20, Z1)
		buffer.writef32(ClipA, 24, X2); buffer.writef32(ClipA, 28, Y2); buffer.writef32(ClipA, 32, Z2)
		local Count = 3 :: number
		if IsQuad then buffer.writef32(ClipA, 36, X3); buffer.writef32(ClipA, 40, Y3); buffer.writef32(ClipA, 44, Z3); Count = 4 end

		local Src, Dst = ClipA, ClipB
		if bit32.btest(UnionMask, 1) then Count = PolygonMath.ClipPlaneXYZ(Src, Count, Dst, 1, NEAR_CLIP); if Count < 3 then return 0 end; Src, Dst = Dst, Src end
		if bit32.btest(UnionMask, 2) then Count = PolygonMath.ClipPlaneXYZ(Src, Count, Dst, 2, FAR_CLIP); if Count < 3 then return 0 end; Src, Dst = Dst, Src end
		if bit32.btest(UnionMask, 4) then Count = PolygonMath.ClipPlaneXYZ(Src, Count, Dst, 3, GuardX); if Count < 3 then return 0 end; Src, Dst = Dst, Src end
		if bit32.btest(UnionMask, 8) then Count = PolygonMath.ClipPlaneXYZ(Src, Count, Dst, 4, GuardX); if Count < 3 then return 0 end; Src, Dst = Dst, Src end
		if bit32.btest(UnionMask, 16) then Count = PolygonMath.ClipPlaneXYZ(Src, Count, Dst, 5, GuardY); if Count < 3 then return 0 end; Src, Dst = Dst, Src end
		if bit32.btest(UnionMask, 32) then Count = PolygonMath.ClipPlaneXYZ(Src, Count, Dst, 6, GuardY); if Count < 3 then return 0 end; Src, Dst = Dst, Src end

		for i = 0, Count - 1 do
			const SOff = i * 12 :: number
			writeProjectedPosOnly(ProjVerts, i * 24, buffer.readf32(Src, SOff), buffer.readf32(Src, SOff + 4), 1 / buffer.readf32(Src, SOff + 8), Focal, HalfW, HalfH)
		end
		return Count
	end

	const U2, V2 = ScaleU, if IsQuad then 0 else ScaleV
	if UnionMask == 0 then
		writeProjectedVertex(ProjVerts, 0, X0, Y0, 1 / Z0, 0, ScaleV, Focal, HalfW, HalfH)
		writeProjectedVertex(ProjVerts, 24, X1, Y1, 1 / Z1, 0, 0, Focal, HalfW, HalfH)
		writeProjectedVertex(ProjVerts, 48, X2, Y2, 1 / Z2, U2, V2, Focal, HalfW, HalfH)
		if IsQuad then writeProjectedVertex(ProjVerts, 72, X3, Y3, 1 / Z3, ScaleU, ScaleV, Focal, HalfW, HalfH); return 4 end
		return 3
	end

	buffer.writef32(ClipA, 0, X0); buffer.writef32(ClipA, 4, Y0); buffer.writef32(ClipA, 8, Z0); buffer.writef32(ClipA, 12, 0); buffer.writef32(ClipA, 16, ScaleV)
	buffer.writef32(ClipA, 24, X1); buffer.writef32(ClipA, 28, Y1); buffer.writef32(ClipA, 32, Z1); buffer.writef32(ClipA, 36, 0); buffer.writef32(ClipA, 40, 0)
	buffer.writef32(ClipA, 48, X2); buffer.writef32(ClipA, 52, Y2); buffer.writef32(ClipA, 56, Z2); buffer.writef32(ClipA, 60, U2); buffer.writef32(ClipA, 64, V2)
	local Count = 3 :: number
	if IsQuad then buffer.writef32(ClipA, 72, X3); buffer.writef32(ClipA, 76, Y3); buffer.writef32(ClipA, 80, Z3); buffer.writef32(ClipA, 84, ScaleU); buffer.writef32(ClipA, 88, ScaleV); Count = 4 end

	local Src, Dst = ClipA, ClipB
	if bit32.btest(UnionMask, 1) then Count = PolygonMath.ClipPlaneXYZUV(Src, Count, Dst, 1, NEAR_CLIP); if Count < 3 then return 0 end; Src, Dst = Dst, Src end
	if bit32.btest(UnionMask, 2) then Count = PolygonMath.ClipPlaneXYZUV(Src, Count, Dst, 2, FAR_CLIP); if Count < 3 then return 0 end; Src, Dst = Dst, Src end
	if bit32.btest(UnionMask, 4) then Count = PolygonMath.ClipPlaneXYZUV(Src, Count, Dst, 3, GuardX); if Count < 3 then return 0 end; Src, Dst = Dst, Src end
	if bit32.btest(UnionMask, 8) then Count = PolygonMath.ClipPlaneXYZUV(Src, Count, Dst, 4, GuardX); if Count < 3 then return 0 end; Src, Dst = Dst, Src end
	if bit32.btest(UnionMask, 16) then Count = PolygonMath.ClipPlaneXYZUV(Src, Count, Dst, 5, GuardY); if Count < 3 then return 0 end; Src, Dst = Dst, Src end
	if bit32.btest(UnionMask, 32) then Count = PolygonMath.ClipPlaneXYZUV(Src, Count, Dst, 6, GuardY); if Count < 3 then return 0 end; Src, Dst = Dst, Src end

	for i = 0, Count - 1 do
		const Off = i * 24 :: number
		writeProjectedVertex(ProjVerts, Off, buffer.readf32(Src, Off), buffer.readf32(Src, Off + 4), 1 / buffer.readf32(Src, Off + 8), buffer.readf32(Src, Off + 12), buffer.readf32(Src, Off + 16), Focal, HalfW, HalfH)
	end
	return Count
end

return ClipPolygonHelper
