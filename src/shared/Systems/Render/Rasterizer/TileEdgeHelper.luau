--!strict
--!native
--!optimize 2

-- Variables --
local TileEdgeHelper = {}

-- Functions --

--[=[
	Computes left/right scanline edge intercept steppers for a partially covered tile.
]=]
function TileEdgeHelper.ComputePartialEdgeSteppers(
	E0: number, E1: number, E2: number,
	E0SX: number, E1SX: number, E2SX: number,
	E0SY: number, E1SY: number, E2SY: number,
	RowStart: number, ColMin: number, ColMax: number
): (number, number, number, number, number, number, number, number)
	local LX0, LStep0, LX1, LStep1 = ColMin, 0, ColMin, 0
	local RX0, RStep0, RX1, RStep1 = ColMax, 0, ColMax, 0
	local HasL0, HasR0 = false, false

	if E0SX > 0 then
		const Inv = 1 / E0SX :: number
		LX0, LStep0, HasL0 = -(E0 + RowStart * E0SY) * Inv - 1e-9, -E0SY * Inv, true
	elseif E0SX < 0 then
		const Inv = 1 / E0SX :: number
		RX0, RStep0, HasR0 = -(E0 + RowStart * E0SY) * Inv + 1e-9, -E0SY * Inv, true
	end

	if E1SX > 0 then
		const Inv = 1 / E1SX :: number
		const XV, XS = -(E1 + RowStart * E1SY) * Inv - 1e-9, -E1SY * Inv
		if not HasL0 then
			LX0, LStep0, HasL0 = XV, XS, true
		else
			LX1, LStep1 = XV, XS
		end
	elseif E1SX < 0 then
		const Inv = 1 / E1SX :: number
		const XV, XS = -(E1 + RowStart * E1SY) * Inv + 1e-9, -E1SY * Inv
		if not HasR0 then
			RX0, RStep0, HasR0 = XV, XS, true
		else
			RX1, RStep1 = XV, XS
		end
	end

	if E2SX > 0 then
		const Inv = 1 / E2SX :: number
		const XV, XS = -(E2 + RowStart * E2SY) * Inv - 1e-9, -E2SY * Inv
		if not HasL0 then
			LX0, LStep0 = XV, XS
		else
			LX1, LStep1 = XV, XS
		end
	elseif E2SX < 0 then
		const Inv = 1 / E2SX :: number
		const XV, XS = -(E2 + RowStart * E2SY) * Inv + 1e-9, -E2SY * Inv
		if not HasR0 then
			RX0, RStep0 = XV, XS
		else
			RX1, RStep1 = XV, XS
		end
	end

	return LX0, LStep0, LX1, LStep1, RX0, RStep0, RX1, RStep1
end

--[=[
	Tightens `[RowStartIn, RowEndIn]` against horizontal (`E*SX == 0`) half-space edges.
]=]
function TileEdgeHelper.ClampHorizontalRowBounds(
	E0: number, E1: number, E2: number,
	E0SX: number, E1SX: number, E2SX: number,
	E0SY: number, E1SY: number, E2SY: number,
	RowStartIn: number, RowEndIn: number
): (number, number)
	local RowStart, RowEnd = RowStartIn, RowEndIn
	if E0SX == 0 then
		const EVal = E0 + RowStart * E0SY :: number
		if EVal < 0 and E0SY <= 0 then
			return 1, 0
		elseif EVal < 0 and E0SY > 0 then
			RowStart += (-EVal + E0SY - 1) // E0SY
		elseif E0SY < 0 then
			RowEnd = math.min(RowEnd, RowStart + EVal // -E0SY)
		end
	end
	if E1SX == 0 then
		const EVal = E1 + RowStart * E1SY :: number
		if EVal < 0 and E1SY <= 0 then
			return 1, 0
		elseif EVal < 0 and E1SY > 0 then
			RowStart += (-EVal + E1SY - 1) // E1SY
		elseif E1SY < 0 then
			RowEnd = math.min(RowEnd, RowStart + EVal // -E1SY)
		end
	end
	if E2SX == 0 then
		const EVal = E2 + RowStart * E2SY :: number
		if EVal < 0 and E2SY <= 0 then
			return 1, 0
		elseif EVal < 0 and E2SY > 0 then
			RowStart += (-EVal + E2SY - 1) // E2SY
		elseif E2SY < 0 then
			RowEnd = math.min(RowEnd, RowStart + EVal // -E2SY)
		end
	end
	return RowStart, RowEnd
end

--[=[
	Fills a solid-color `FullCover` tile directly into `BandPixelBuf` without touching `TilePixelBuf`.
]=]
function TileEdgeHelper.WriteSolidTileDirectToBand(
	BandPixelBuf: buffer,
	DstStartOff: number,
	BandRowStride: number,
	TileW: number,
	TileH: number,
	PackedColor: number
)
	const TileRowBytes = TileW * 4 :: number
	const UnrollDelta = TileRowBytes - 16 :: number
	local RowOff = DstStartOff :: number
	for _ = 0, TileH - 1 do
		local Off = RowOff :: number
		const UnrollLim = RowOff + UnrollDelta :: number
		const RowEnd = RowOff + TileRowBytes :: number
		while Off <= UnrollLim do
			buffer.writeu32(BandPixelBuf, Off, PackedColor)
			buffer.writeu32(BandPixelBuf, Off + 4, PackedColor)
			buffer.writeu32(BandPixelBuf, Off + 8, PackedColor)
			buffer.writeu32(BandPixelBuf, Off + 12, PackedColor)
			Off += 16
		end
		while Off < RowEnd do
			buffer.writeu32(BandPixelBuf, Off, PackedColor)
			Off += 4
		end
		RowOff += BandRowStride
	end
end

--[=[
	Scans `ZBuf` (4x-unrolled) for the minimum `1/Z` across the tile, returning `0` if any pixel is uncovered.
]=]
function TileEdgeHelper.ComputeTileZMin(ZBuf: buffer, TileBytes: number): number
	local MinZ = math.huge :: number
	local Off = 0 :: number
	const UnrollLim = TileBytes - 16 :: number
	while Off <= UnrollLim do
		const M = math.min(
			buffer.readf32(ZBuf, Off),
			buffer.readf32(ZBuf, Off + 4),
			buffer.readf32(ZBuf, Off + 8),
			buffer.readf32(ZBuf, Off + 12)
		) :: number
		if M <= 0 then
			return 0
		end
		if M < MinZ then
			MinZ = M
		end
		Off += 16
	end
	while Off < TileBytes do
		const ZVal = buffer.readf32(ZBuf, Off) :: number
		if ZVal <= 0 then
			return 0
		end
		if ZVal < MinZ then
			MinZ = ZVal
		end
		Off += 4
	end
	return if MinZ < math.huge then MinZ else 0
end

return TileEdgeHelper
