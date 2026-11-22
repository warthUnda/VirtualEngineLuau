--!strict
--!native
--!optimize 2

--[=[
	@class MathModule
	Sutherland-Hodgman UV polygon clipping helper.
]=]

-- Tables --
local MathModule = {}

-- Functions --
-- ============================================================================
-- 1. SUTHERLAND-HODGMAN UV POLYGON CLIPPING
-- ============================================================================

--[=[
	Clips a UV-attributed polygon (24-byte padded stride: X, Y, Z, U, V, +4B pad) against an arbitrary half-space plane using Sutherland-Hodgman.
	@param Input buffer -- Source polygon vertex buffer.
	@param InputCount number -- Number of input polygon vertices.
	@param Output buffer -- Destination clipped polygon vertex buffer.
	@param PlaneNormal vector -- Inward half-space plane normal.
	@param PlaneOffset number -- Half-space plane offset D in dot(P, N) + D >= 0.
	@return number -- Output clipped vertex count.
]=]
function MathModule.ClipPolygonUV(
	Input: buffer,
	InputCount: number,
	Output: buffer,
	PlaneNormal: vector,
	PlaneOffset: number
): number
	if InputCount == 0 then
		return 0
	end

	const Nx, Ny, Nz = PlaneNormal.x, PlaneNormal.y, PlaneNormal.z
	local OutputCount = 0 :: number
	const LastOffset = (InputCount - 1) * 24 :: number
	local PrevX = buffer.readf32(Input, LastOffset) :: number
	local PrevY = buffer.readf32(Input, LastOffset + 4) :: number
	local PrevZ = buffer.readf32(Input, LastOffset + 8) :: number
	local PrevU = buffer.readf32(Input, LastOffset + 12) :: number
	local PrevV = buffer.readf32(Input, LastOffset + 16) :: number
	local PrevDist = PrevX * Nx + PrevY * Ny + PrevZ * Nz + PlaneOffset :: number

	for i = 0, InputCount - 1 do
		const ReadOff = i * 24 :: number
		const CurX = buffer.readf32(Input, ReadOff) :: number
		const CurY = buffer.readf32(Input, ReadOff + 4) :: number
		const CurZ = buffer.readf32(Input, ReadOff + 8) :: number
		const CurU = buffer.readf32(Input, ReadOff + 12) :: number
		const CurV = buffer.readf32(Input, ReadOff + 16) :: number
		const CurDist = CurX * Nx + CurY * Ny + CurZ * Nz + PlaneOffset :: number
		const PrevIn = PrevDist >= 0 :: boolean
		const CurIn = CurDist >= 0 :: boolean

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

		PrevX, PrevY, PrevZ = CurX, CurY, CurZ
		PrevU, PrevV = CurU, CurV
		PrevDist = CurDist
	end

	return OutputCount
end

return MathModule
