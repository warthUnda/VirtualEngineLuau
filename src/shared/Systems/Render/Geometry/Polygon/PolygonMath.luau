--!strict
--!native
--!optimize 2

--[=[
	@class PolygonMath
	Cohen-Sutherland frustum outcode testing and specialized 12-byte (`XYZ`) / 24-byte (`XYZUV`)
	Sutherland-Hodgman plane clipping primitives for `ClipPolygonHelper`.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Libraries --
const RenderConfig =
	require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Configs"):WaitForChild("RenderConfig"))

-- Configs --
const NEAR_CLIP = RenderConfig.RenderNearClip :: number
const FAR_CLIP = RenderConfig.RenderFarClip :: number

-- Tables --
local PolygonMath = {}

-- Functions --
-- ============================================================================
-- 1. FRUSTUM OUTCODES & SUTHERLAND-HODGMAN PLANE CLIPPING
-- ============================================================================

--[=[
	Computes a 6-bit guard-band frustum outcode for a camera-space vertex.
	@param X number -- Camera-space X coordinate.
	@param Y number -- Camera-space Y coordinate.
	@param Z number -- Camera-space Z depth.
	@param GuardX number -- Horizontal guard-band slope.
	@param GuardY number -- Vertical guard-band slope.
	@return number -- 6-bit Cohen-Sutherland outcode mask.
]=]
function PolygonMath.ComputeOutcode(X: number, Y: number, Z: number, GuardX: number, GuardY: number): number
	return (if Z < NEAR_CLIP then 1 else 0)
		+ (if Z > FAR_CLIP then 2 else 0)
		+ (if X < -GuardX * Z then 4 else 0)
		+ (if X > GuardX * Z then 8 else 0)
		+ (if Y < -GuardY * Z then 16 else 0)
		+ (if Y > GuardY * Z then 32 else 0)
end

--[=[
	Clips a 12-byte-per-vertex `(X, Y, Z)` polygon buffer against one frustum plane.
	@param Input buffer -- Source polygon buffer.
	@param InputCount number -- Input vertex count.
	@param Output buffer -- Destination polygon buffer.
	@param PlaneKind number -- Frustum plane selector (`1..6`).
	@param Param number -- Plane parameter (`NEAR_CLIP`, `FAR_CLIP`, `GuardX`, or `GuardY`).
	@return number -- Clipped output vertex count.
]=]
function PolygonMath.ClipPlaneXYZ(Input: buffer, InputCount: number, Output: buffer, PlaneKind: number, Param: number): number
	if InputCount == 0 then
		return 0
	end
	local OutputCount = 0 :: number
	const LastOff = (InputCount - 1) * 12 :: number
	local PrevX, PrevY, PrevZ =
		buffer.readf32(Input, LastOff), buffer.readf32(Input, LastOff + 4), buffer.readf32(Input, LastOff + 8)
	local PrevDist = if PlaneKind == 1
		then (PrevZ - Param)
		elseif PlaneKind == 2 then (Param - PrevZ)
		elseif PlaneKind == 3 then (PrevX + PrevZ * Param)
		elseif PlaneKind == 4 then (PrevZ * Param - PrevX)
		elseif PlaneKind == 5 then (PrevY + PrevZ * Param)
		else (PrevZ * Param - PrevY) :: number

	for i = 0, InputCount - 1 do
		const ReadOff = i * 12 :: number
		const CurX, CurY, CurZ =
			buffer.readf32(Input, ReadOff), buffer.readf32(Input, ReadOff + 4), buffer.readf32(Input, ReadOff + 8)
		const CurDist = if PlaneKind == 1
			then (CurZ - Param)
			elseif PlaneKind == 2 then (Param - CurZ)
			elseif PlaneKind == 3 then (CurX + CurZ * Param)
			elseif PlaneKind == 4 then (CurZ * Param - CurX)
			elseif PlaneKind == 5 then (CurY + CurZ * Param)
			else (CurZ * Param - CurY) :: number
		const PrevIn, CurIn = PrevDist >= 0, CurDist >= 0

		if PrevIn ~= CurIn then
			const T = PrevDist / (PrevDist - CurDist) :: number
			const WriteOff = OutputCount * 12 :: number
			buffer.writef32(Output, WriteOff, PrevX + (CurX - PrevX) * T)
			buffer.writef32(Output, WriteOff + 4, PrevY + (CurY - PrevY) * T)
			buffer.writef32(Output, WriteOff + 8, PrevZ + (CurZ - PrevZ) * T)
			OutputCount += 1
		end
		if CurIn then
			const WriteOff = OutputCount * 12 :: number
			buffer.writef32(Output, WriteOff, CurX)
			buffer.writef32(Output, WriteOff + 4, CurY)
			buffer.writef32(Output, WriteOff + 8, CurZ)
			OutputCount += 1
		end
		PrevX, PrevY, PrevZ, PrevDist = CurX, CurY, CurZ, CurDist
	end
	return OutputCount
end

--[=[
	Clips a 24-byte-per-vertex `(X, Y, Z, U, V)` polygon buffer against one frustum plane.
	@param Input buffer -- Source polygon buffer.
	@param InputCount number -- Input vertex count.
	@param Output buffer -- Destination polygon buffer.
	@param PlaneKind number -- Frustum plane selector (`1..6`).
	@param Param number -- Plane parameter (`NEAR_CLIP`, `FAR_CLIP`, `GuardX`, or `GuardY`).
	@return number -- Clipped output vertex count.
]=]
function PolygonMath.ClipPlaneXYZUV(
	Input: buffer,
	InputCount: number,
	Output: buffer,
	PlaneKind: number,
	Param: number
): number
	if InputCount == 0 then
		return 0
	end
	local OutputCount = 0 :: number
	const LastOff = (InputCount - 1) * 24 :: number
	local PrevX, PrevY, PrevZ =
		buffer.readf32(Input, LastOff), buffer.readf32(Input, LastOff + 4), buffer.readf32(Input, LastOff + 8)
	local PrevU, PrevV = buffer.readf32(Input, LastOff + 12), buffer.readf32(Input, LastOff + 16)
	local PrevDist = if PlaneKind == 1
		then (PrevZ - Param)
		elseif PlaneKind == 2 then (Param - PrevZ)
		elseif PlaneKind == 3 then (PrevX + PrevZ * Param)
		elseif PlaneKind == 4 then (PrevZ * Param - PrevX)
		elseif PlaneKind == 5 then (PrevY + PrevZ * Param)
		else (PrevZ * Param - PrevY) :: number

	for i = 0, InputCount - 1 do
		const ReadOff = i * 24 :: number
		const CurX, CurY, CurZ =
			buffer.readf32(Input, ReadOff), buffer.readf32(Input, ReadOff + 4), buffer.readf32(Input, ReadOff + 8)
		const CurU, CurV = buffer.readf32(Input, ReadOff + 12), buffer.readf32(Input, ReadOff + 16)
		const CurDist = if PlaneKind == 1
			then (CurZ - Param)
			elseif PlaneKind == 2 then (Param - CurZ)
			elseif PlaneKind == 3 then (CurX + CurZ * Param)
			elseif PlaneKind == 4 then (CurZ * Param - CurX)
			elseif PlaneKind == 5 then (CurY + CurZ * Param)
			else (CurZ * Param - CurY) :: number
		const PrevIn, CurIn = PrevDist >= 0, CurDist >= 0

		if PrevIn ~= CurIn then
			const T = PrevDist / (PrevDist - CurDist) :: number
			const WriteOff = OutputCount * 24 :: number
			buffer.writef32(Output, WriteOff, PrevX + (CurX - PrevX) * T)
			buffer.writef32(Output, WriteOff + 4, PrevY + (CurY - PrevY) * T)
			buffer.writef32(Output, WriteOff + 8, PrevZ + (CurZ - PrevZ) * T)
			buffer.writef32(Output, WriteOff + 12, PrevU + (CurU - PrevU) * T)
			buffer.writef32(Output, WriteOff + 16, PrevV + (CurV - PrevV) * T)
			OutputCount += 1
		end
		if CurIn then
			const WriteOff = OutputCount * 24 :: number
			buffer.writef32(Output, WriteOff, CurX)
			buffer.writef32(Output, WriteOff + 4, CurY)
			buffer.writef32(Output, WriteOff + 8, CurZ)
			buffer.writef32(Output, WriteOff + 12, CurU)
			buffer.writef32(Output, WriteOff + 16, CurV)
			OutputCount += 1
		end
		PrevX, PrevY, PrevZ, PrevU, PrevV, PrevDist = CurX, CurY, CurZ, CurU, CurV, CurDist
	end
	return OutputCount
end

return PolygonMath
