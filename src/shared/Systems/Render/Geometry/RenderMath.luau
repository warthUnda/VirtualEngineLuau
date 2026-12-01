--!strict
--!native
--!optimize 2

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Imports --
const RenderConfig =
	require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Configs"):WaitForChild("RenderConfig"))
const ClipPolygonHelper = require(script.Parent:WaitForChild("Polygon"):WaitForChild("ClipPolygonHelper"))

-- Settings --
const NEAR_CLIP = RenderConfig.RenderNearClip :: number
const FAR_CLIP = RenderConfig.RenderFarClip :: number
const GUARD_BAND_SCALE = RenderConfig.GuardBandScale :: number

export type CameraFrame = {
	Pos: vector, Right: vector, Up: vector, Look: vector,
	CamColX: vector?, CamColY: vector?, CamColZ: vector?,
	FocalLength: number, GuardBandX: number, GuardBandY: number,
	Width: number, Height: number, HalfWidth: number, HalfHeight: number,
	PlaneLeft: vector, PlaneRight: vector, PlaneBottom: vector, PlaneTop: vector,
}

export type ClipScratch = ClipPolygonHelper.ClipScratch

-- Variables --
local RenderMath = {
	ClipAndProjectFace = ClipPolygonHelper.ClipAndProjectFace,
}

-- Functions --

local function readVec3(Buf: buffer, Off: number): vector
	return vector.create(buffer.readf32(Buf, Off), buffer.readf32(Buf, Off + 4), buffer.readf32(Buf, Off + 8))
end

--[=[
	Transforms a flat `VertexBuffer` (`12B` `f32x3` stride) into `CameraVertices` without eager `1/Z` divides.
]=]
function RenderMath.TransformShapeVertexBuffer(
	PositionBuffer: buffer, DirectionsBuffer: buffer, SizeBuffer: buffer,
	ComponentOffset: number, DirectionOffset: number,
	VertexBuffer: buffer, VertexCount: number, CameraVertices: buffer,
	Cam: CameraFrame, SunVec: vector
): (boolean, vector, vector, vector, boolean)
	const HalfSize = readVec3(SizeBuffer, ComponentOffset) * 0.5
	if HalfSize.x <= 0 or HalfSize.y <= 0 or HalfSize.z <= 0 then
		return false, vector.zero, vector.zero, vector.zero, false
	end

	const CamPos, CamRight, CamUp, CamLook = Cam.Pos, Cam.Right, Cam.Up, Cam.Look
	const RelPos = readVec3(PositionBuffer, ComponentOffset) - CamPos
	const CenterZ = vector.dot(RelPos, CamLook) :: number

	const RightAxis = readVec3(DirectionsBuffer, DirectionOffset)
	const UpAxis = readVec3(DirectionsBuffer, DirectionOffset + 12)
	const LookAxis = readVec3(DirectionsBuffer, DirectionOffset + 24)

	const WR, WU, WL = RightAxis * HalfSize.x, UpAxis * HalfSize.y, LookAxis * HalfSize.z
	const RZ, UZ, LZ = vector.dot(WR, CamLook), vector.dot(WU, CamLook), vector.dot(WL, CamLook)
	const ExtZ = math.abs(RZ) + math.abs(UZ) + math.abs(LZ) :: number
	const MaxZ, MinZ = CenterZ + ExtZ, CenterZ - ExtZ
	if MaxZ < NEAR_CLIP or MinZ > FAR_CLIP then
		return false, vector.zero, vector.zero, vector.zero, false
	end

	const CenterX, CenterY = vector.dot(RelPos, CamRight), vector.dot(RelPos, CamUp)
	const CamR = vector.create(vector.dot(WR, CamRight), vector.dot(WR, CamUp), RZ)
	const CamU = vector.create(vector.dot(WU, CamRight), vector.dot(WU, CamUp), UZ)
	const CamL = vector.create(vector.dot(WL, CamRight), vector.dot(WL, CamUp), LZ)

	const GuardX, GuardY, Focal = Cam.GuardBandX, Cam.GuardBandY, Cam.FocalLength
	const ClampedMaxZ = math.max(MaxZ, NEAR_CLIP) :: number
	const ExtX = math.abs(CamR.x) + math.abs(CamU.x) + math.abs(CamL.x) :: number
	if math.abs(CenterX) - ExtX > ClampedMaxZ * GuardX then
		return false, vector.zero, vector.zero, vector.zero, false
	end
	const ExtY = math.abs(CamR.y) + math.abs(CamU.y) + math.abs(CamL.y) :: number
	if math.abs(CenterY) - ExtY > ClampedMaxZ * GuardY then
		return false, vector.zero, vector.zero, vector.zero, false
	end
	if MinZ >= NEAR_CLIP then
		const SubPixelLimit = 0.25 * MinZ :: number
		if ExtX * Focal < SubPixelLimit and ExtY * Focal < SubPixelLimit then
			return false, vector.zero, vector.zero, vector.zero, false
		end
	end

	const AllInside = (
		MinZ >= NEAR_CLIP and MaxZ <= FAR_CLIP
		and (math.abs(CenterX) + ExtX) <= MinZ * GuardX
		and (math.abs(CenterY) + ExtY) <= MinZ * GuardY
	) :: boolean

	const CamCenter = vector.create(CenterX, CenterY, CenterZ)
	for VOff = 0, (VertexCount - 1) * 12, 12 do
		const CamV = CamCenter + CamR * buffer.readf32(VertexBuffer, VOff) + CamU * buffer.readf32(VertexBuffer, VOff + 4) + CamL * buffer.readf32(VertexBuffer, VOff + 8)
		buffer.writef32(CameraVertices, VOff, CamV.x)
		buffer.writef32(CameraVertices, VOff + 4, CamV.y)
		buffer.writef32(CameraVertices, VOff + 8, CamV.z)
	end

	const LocalCam = vector.create(-vector.dot(RelPos, RightAxis), -vector.dot(RelPos, UpAxis), -vector.dot(RelPos, LookAxis))
	const LocalSun = vector.create(vector.dot(RightAxis, SunVec), vector.dot(UpAxis, SunVec), vector.dot(LookAxis, SunVec))
	return true, LocalCam, HalfSize, LocalSun, AllInside
end

--[=[
	Transforms `{ vector }` local vertices into `CameraVertices` (and `ProjOutBuf` when unclipped).
]=]
function RenderMath.TransformShapeCameraVertices(
	PositionBuffer: buffer, DirectionsBuffer: buffer, SizeBuffer: buffer,
	ComponentOffset: number, DirectionOffset: number,
	LocalVertices: { vector }, VertexCount: number, CameraVertices: buffer,
	CamPos: vector, CamRight: vector, CamUp: vector, CamLook: vector, SunVec: vector,
	GuardBandX: number?, GuardBandY: number?, ProjOutBuf: buffer?, FocalLength: number?, HalfW: number?, HalfH: number?
): (boolean, vector, vector, vector, boolean)
	const HalfSize = readVec3(SizeBuffer, ComponentOffset) * 0.5
	if HalfSize.x <= 0 or HalfSize.y <= 0 or HalfSize.z <= 0 then
		return false, vector.zero, vector.zero, vector.zero, false
	end

	const RelativePosition = readVec3(PositionBuffer, ComponentOffset) - CamPos
	const CameraSpaceCenterZ = vector.dot(RelativePosition, CamLook) :: number
	const RightAxis = readVec3(DirectionsBuffer, DirectionOffset)
	const UpAxis = readVec3(DirectionsBuffer, DirectionOffset + 12)
	const LookAxis = readVec3(DirectionsBuffer, DirectionOffset + 24)

	const WR, WU, WL = RightAxis * HalfSize.x, UpAxis * HalfSize.y, LookAxis * HalfSize.z
	const RZ, UZ, LZ = vector.dot(WR, CamLook), vector.dot(WU, CamLook), vector.dot(WL, CamLook)
	const ExtZ = math.abs(RZ) + math.abs(UZ) + math.abs(LZ) :: number
	const MaxDepthZ, MinDepthZ = CameraSpaceCenterZ + ExtZ, CameraSpaceCenterZ - ExtZ
	if MaxDepthZ < NEAR_CLIP or MinDepthZ > FAR_CLIP then
		return false, vector.zero, vector.zero, vector.zero, false
	end

	const CenterX, CenterY = vector.dot(RelativePosition, CamRight), vector.dot(RelativePosition, CamUp)
	const CameraSpaceCenter = vector.create(CenterX, CenterY, CameraSpaceCenterZ)
	const CamR = vector.create(vector.dot(WR, CamRight), vector.dot(WR, CamUp), RZ)
	const CamU = vector.create(vector.dot(WU, CamRight), vector.dot(WU, CamUp), UZ)
	const CamL = vector.create(vector.dot(WL, CamRight), vector.dot(WL, CamUp), LZ)

	local AllInside = false :: boolean
	if GuardBandX and GuardBandY then
		const ClampedMaxDepth = math.max(MaxDepthZ, NEAR_CLIP) :: number
		const ExtentX = math.abs(CamR.x) + math.abs(CamU.x) + math.abs(CamL.x) :: number
		const ExtentY = math.abs(CamR.y) + math.abs(CamU.y) + math.abs(CamL.y) :: number
		if math.abs(CenterX) - ExtentX > ClampedMaxDepth * GuardBandX or math.abs(CenterY) - ExtentY > ClampedMaxDepth * GuardBandY then
			return false, vector.zero, vector.zero, vector.zero, false
		end
		if FocalLength ~= nil and MinDepthZ >= NEAR_CLIP then
			const SubPixelLimit = 0.25 * MinDepthZ :: number
			if ExtentX * FocalLength < SubPixelLimit and ExtentY * FocalLength < SubPixelLimit then
				return false, vector.zero, vector.zero, vector.zero, false
			end
		end
		AllInside = MinDepthZ >= NEAR_CLIP and MaxDepthZ <= FAR_CLIP
			and (math.abs(CenterX) + ExtentX) <= MinDepthZ * GuardBandX
			and (math.abs(CenterY) + ExtentY) <= MinDepthZ * GuardBandY
	end

	if AllInside and ProjOutBuf ~= nil and FocalLength ~= nil and HalfW ~= nil and HalfH ~= nil then
		for VertexIndex = 1, VertexCount do
			const LocalVertex, VertexOffset = LocalVertices[VertexIndex], (VertexIndex - 1) * 12
			const CamV = CameraSpaceCenter + CamR * LocalVertex.x + CamU * LocalVertex.y + CamL * LocalVertex.z
			const IZ = 1 / CamV.z :: number
			const Sc = IZ * FocalLength :: number
			buffer.writef32(ProjOutBuf, VertexOffset, math.floor(CamV.x * Sc + HalfW))
			buffer.writef32(ProjOutBuf, VertexOffset + 4, math.floor(-CamV.y * Sc + HalfH))
			buffer.writef32(ProjOutBuf, VertexOffset + 8, IZ)
		end
	else
		for VertexIndex = 1, VertexCount do
			const LocalVertex, VertexOffset = LocalVertices[VertexIndex], (VertexIndex - 1) * 12
			const CamV = CameraSpaceCenter + CamR * LocalVertex.x + CamU * LocalVertex.y + CamL * LocalVertex.z
			buffer.writef32(CameraVertices, VertexOffset, CamV.x)
			buffer.writef32(CameraVertices, VertexOffset + 4, CamV.y)
			buffer.writef32(CameraVertices, VertexOffset + 8, CamV.z)
		end
	end

	const LocalCam = vector.create(-vector.dot(RelativePosition, RightAxis), -vector.dot(RelativePosition, UpAxis), -vector.dot(RelativePosition, LookAxis))
	const LocalSun = vector.create(vector.dot(RightAxis, SunVec), vector.dot(UpAxis, SunVec), vector.dot(LookAxis, SunVec))
	return true, LocalCam, HalfSize, LocalSun, AllInside
end

--[=[
	Computes `(FocalLength, GuardBandX, GuardBandY)` from vertical FOV and active resolution.
]=]
function RenderMath.GetProjectionParameters(FovY: number, WIDTH: number, HEIGHT: number): (number, number, number)
	const FocalLength = (HEIGHT * 0.5) / math.tan(math.rad(FovY) * 0.5) :: number
	return FocalLength, (WIDTH * 0.5 * GUARD_BAND_SCALE) / FocalLength, (HEIGHT * 0.5 * GUARD_BAND_SCALE) / FocalLength
end

--[=[
	Populates `State.CameraFrame` vectors, transposed basis columns, and frustum planes.
]=]
function RenderMath.SyncCameraFrame(State: any, CameraCFrame: CFrame, CameraFOV: number, Width: number, Height: number)
	const CamFrame = State.CameraFrame
	const Pos, Right, Up, Look = CameraCFrame.Position, CameraCFrame.RightVector, CameraCFrame.UpVector, CameraCFrame.LookVector
	CamFrame.Pos = vector.create(Pos.X, Pos.Y, Pos.Z)
	CamFrame.Right = vector.create(Right.X, Right.Y, Right.Z)
	CamFrame.Up = vector.create(Up.X, Up.Y, Up.Z)
	CamFrame.Look = vector.create(Look.X, Look.Y, Look.Z)
	CamFrame.CamColX = vector.create(Right.X, Up.X, Look.X)
	CamFrame.CamColY = vector.create(Right.Y, Up.Y, Look.Y)
	CamFrame.CamColZ = vector.create(Right.Z, Up.Z, Look.Z)

	const FocalLength: number, GuardX: number, GuardY: number = RenderMath.GetProjectionParameters(CameraFOV, Width, Height)
	CamFrame.FocalLength, CamFrame.GuardBandX, CamFrame.GuardBandY = FocalLength, GuardX, GuardY
	CamFrame.Width, CamFrame.Height, CamFrame.HalfWidth, CamFrame.HalfHeight = Width, Height, Width * 0.5, Height * 0.5
	CamFrame.PlaneLeft, CamFrame.PlaneRight = vector.create(1, 0, GuardX), vector.create(-1, 0, GuardX)
	CamFrame.PlaneBottom, CamFrame.PlaneTop = vector.create(0, 1, GuardY), vector.create(0, -1, GuardY)
end

--[=[
	Packs `CameraFrame`, `ClockTime`, and optional `BandWeights` into a flat `buffer` (zero table serialization).
]=]
function RenderMath.PackCameraFrame(
	Buf: buffer, Cam: any, ClockTime: number, BandWeights: { number }?, WorkerCount: number
)
	const Pos, Right, Up, Look = Cam.Pos, Cam.Right, Cam.Up, Cam.Look
	const Sun = Cam.SunVec or vector.create(0, 1, 0)
	buffer.writef32(Buf, 0, Pos.x); buffer.writef32(Buf, 4, Pos.y); buffer.writef32(Buf, 8, Pos.z)
	buffer.writef32(Buf, 12, Right.x); buffer.writef32(Buf, 16, Right.y); buffer.writef32(Buf, 20, Right.z)
	buffer.writef32(Buf, 24, Up.x); buffer.writef32(Buf, 28, Up.y); buffer.writef32(Buf, 32, Up.z)
	buffer.writef32(Buf, 36, Look.x); buffer.writef32(Buf, 40, Look.y); buffer.writef32(Buf, 44, Look.z)
	buffer.writef32(Buf, 48, Sun.x); buffer.writef32(Buf, 52, Sun.y); buffer.writef32(Buf, 56, Sun.z)
	buffer.writef32(Buf, 60, Cam.FocalLength); buffer.writef32(Buf, 64, Cam.GuardBandX); buffer.writef32(Buf, 68, Cam.GuardBandY)
	buffer.writef32(Buf, 72, Cam.Width); buffer.writef32(Buf, 76, Cam.Height); buffer.writef32(Buf, 80, ClockTime)
	buffer.writef32(Buf, 84, Cam.AmbR or 0.3); buffer.writef32(Buf, 88, Cam.AmbG or 0.3); buffer.writef32(Buf, 92, Cam.AmbB or 0.3)
	buffer.writef32(Buf, 96, Cam.DirR or 0.7); buffer.writef32(Buf, 100, Cam.DirG or 0.7); buffer.writef32(Buf, 104, Cam.DirB or 0.7)
	if BandWeights ~= nil then
		for i = 1, WorkerCount do
			buffer.writef32(Buf, 104 + i * 4, BandWeights[i] or (1 / WorkerCount))
		end
	end
end

--[=[
	Unpacks a flat `CameraFrame` buffer into `OutCam` (and optional `OutBandWeights`), returning `ClockTime`.
]=]
function RenderMath.UnpackCameraFrame(
	Buf: buffer, OutCam: any, OutBandWeights: { number }?, WorkerCount: number?
): number
	const Right, Up, Look = readVec3(Buf, 12), readVec3(Buf, 24), readVec3(Buf, 36)
	const GuardX, GuardY = buffer.readf32(Buf, 64), buffer.readf32(Buf, 68)
	const Width, Height = buffer.readf32(Buf, 72), buffer.readf32(Buf, 76)
	OutCam.Pos, OutCam.Right, OutCam.Up, OutCam.Look = readVec3(Buf, 0), Right, Up, Look
	OutCam.CamColX = vector.create(Right.x, Up.x, Look.x)
	OutCam.CamColY = vector.create(Right.y, Up.y, Look.y)
	OutCam.CamColZ = vector.create(Right.z, Up.z, Look.z)
	OutCam.SunVec = readVec3(Buf, 48)
	OutCam.FocalLength, OutCam.GuardBandX, OutCam.GuardBandY = buffer.readf32(Buf, 60), GuardX, GuardY
	OutCam.Width, OutCam.Height, OutCam.HalfWidth, OutCam.HalfHeight = Width, Height, Width * 0.5, Height * 0.5
	OutCam.PlaneLeft, OutCam.PlaneRight = vector.create(1, 0, GuardX), vector.create(-1, 0, GuardX)
	OutCam.PlaneBottom, OutCam.PlaneTop = vector.create(0, 1, GuardY), vector.create(0, -1, GuardY)
	OutCam.AmbR, OutCam.AmbG, OutCam.AmbB = buffer.readf32(Buf, 84), buffer.readf32(Buf, 88), buffer.readf32(Buf, 92)
	OutCam.DirR, OutCam.DirG, OutCam.DirB = buffer.readf32(Buf, 96), buffer.readf32(Buf, 100), buffer.readf32(Buf, 104)
	if OutBandWeights ~= nil and WorkerCount ~= nil then
		for i = 1, WorkerCount do OutBandWeights[i] = buffer.readf32(Buf, 104 + i * 4) end
	end
	return buffer.readf32(Buf, 80)
end

return RenderMath
