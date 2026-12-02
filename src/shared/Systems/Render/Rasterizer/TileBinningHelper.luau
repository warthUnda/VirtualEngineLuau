--!strict
--!native
--!optimize 2

--[=[
	@class TileBinningHelper
	Reverse head-prepend tile binner with single-buffer 8B linked-list entries and
	precomputed 80B/128B multi-tile triangle setup caches.
]=]

-- Libraries --
const RenderConfig = require(script.Parent.Parent.Parent.Parent:WaitForChild("Configs"):WaitForChild("RenderConfig"))

-- Configs --
const TILE_SIZE = RenderConfig.RasterTileSize :: number
const TILE_MAX_DELTA = TILE_SIZE - 1 :: number
const UNTEXTURED_STRIDE = RenderConfig.UntexturedBufferLayoutSize :: number
const TEXTURED_STRIDE = RenderConfig.RenderBufferLayoutSize :: number
const MAX_WIDTH = RenderConfig.RenderWidth :: number
const MAX_HEIGHT = RenderConfig.RenderHeight :: number
const MAX_TILES = math.ceil(MAX_WIDTH / TILE_SIZE) * math.ceil(MAX_HEIGHT / TILE_SIZE) :: number
const MAX_BIN_ENTRIES = RenderConfig.MaxTileBinEntries :: number
const UNTEX_SPAN_WEIGHT = RenderConfig.UntexturedRowSpanWeight :: number
const UNTEX_BASE_COST = RenderConfig.UntexturedRowBaseCost :: number
const TEX_SPAN_WEIGHT = RenderConfig.TexturedRowSpanWeight :: number
const TEX_BASE_COST = RenderConfig.TexturedRowBaseCost :: number

const TEXTURED_FLAG_BIT = 0x80000000 :: number
const SETUP_FLAG_BIT = 0x40000000 :: number
const OFFSET_VALUE_MASK = 0x3FFFFFFF :: number
const SETUP_UNTEX_STRIDE = 80 :: number
const SETUP_TEX_STRIDE = 128 :: number
const MAX_SETUP_UNTEX = 8192 :: number
const MAX_SETUP_TEX = 4096 :: number

-- Buffers
const TileHead = buffer.create(MAX_TILES * 4) :: buffer
const BinEntries = buffer.create(MAX_BIN_ENTRIES * 8) :: buffer
const SetupUntexBuf = buffer.create(MAX_SETUP_UNTEX * SETUP_UNTEX_STRIDE) :: buffer
const SetupTexBuf = buffer.create(MAX_SETUP_TEX * SETUP_TEX_STRIDE) :: buffer

-- Tables --
local TileBinningHelper = {
	TileHead = TileHead,
	BinEntries = BinEntries,
	SetupUntexBuf = SetupUntexBuf,
	SetupTexBuf = SetupTexBuf,
	TexturedFlagBit = TEXTURED_FLAG_BIT,
	SetupFlagBit = SETUP_FLAG_BIT,
	OffsetValueMask = OFFSET_VALUE_MASK,
}

-- Local Functions --
local function linkTriangleToTiles(
	TxMin: number, TxMax: number,
	TyMin: number, TyMax: number,
	TilesX: number,
	BandStartY: number,
	V0X: number, V0Y: number,
	V1X: number, V1Y: number,
	V2X: number, V2Y: number,
	E0StepX: number, E1StepX: number, E2StepX: number,
	E0StepY: number, E1StepY: number, E2StepY: number,
	PackedRef: number,
	NextBinIn: number
): number
	local NextBin = NextBinIn :: number
	if TxMax <= TxMin and TyMax <= TyMin then
		for Ty = TyMin, TyMax do
			const RowTileBase = Ty * TilesX :: number
			for Tx = TxMin, TxMax do
				if NextBin >= MAX_BIN_ENTRIES then
					return NextBin
				end
				const TileOff = (RowTileBase + Tx) * 4 :: number
				const EntryOff = NextBin * 8 :: number
				buffer.writeu32(BinEntries, EntryOff, PackedRef)
				buffer.writei32(BinEntries, EntryOff + 4, buffer.readi32(TileHead, TileOff))
				buffer.writei32(TileHead, TileOff, NextBin)
				NextBin += 1
			end
		end
		return NextBin
	end

	const StartTileX = TxMin * TILE_SIZE :: number
	const StartTileY = BandStartY + TyMin * TILE_SIZE :: number
	const C0 = (if E0StepX > 0 then TILE_MAX_DELTA * E0StepX else 0)
		+ (if E0StepY > 0 then TILE_MAX_DELTA * E0StepY else 0) :: number
	const C1 = (if E1StepX > 0 then TILE_MAX_DELTA * E1StepX else 0)
		+ (if E1StepY > 0 then TILE_MAX_DELTA * E1StepY else 0) :: number
	const C2 = (if E2StepX > 0 then TILE_MAX_DELTA * E2StepX else 0)
		+ (if E2StepY > 0 then TILE_MAX_DELTA * E2StepY else 0) :: number
	const TileStepX0, TileStepX1, TileStepX2 = E0StepX * TILE_SIZE, E1StepX * TILE_SIZE, E2StepX * TILE_SIZE
	const TileStepY0, TileStepY1, TileStepY2 = E0StepY * TILE_SIZE, E1StepY * TILE_SIZE, E2StepY * TILE_SIZE
	local RowE0 = (StartTileX - V1X) * E0StepX + (StartTileY - V1Y) * E0StepY + C0 :: number
	local RowE1 = (StartTileX - V2X) * E1StepX + (StartTileY - V2Y) * E1StepY + C1 :: number
	local RowE2 = (StartTileX - V0X) * E2StepX + (StartTileY - V0Y) * E2StepY + C2 :: number

	for Ty = TyMin, TyMax do
		const RowTileBase = Ty * TilesX :: number
		local CurE0, CurE1, CurE2 = RowE0, RowE1, RowE2
		for Tx = TxMin, TxMax do
			if CurE0 >= 0 and CurE1 >= 0 and CurE2 >= 0 then
				if NextBin >= MAX_BIN_ENTRIES then
					return NextBin
				end
				const TileOff = (RowTileBase + Tx) * 4 :: number
				const EntryOff = NextBin * 8 :: number
				buffer.writeu32(BinEntries, EntryOff, PackedRef)
				buffer.writei32(BinEntries, EntryOff + 4, buffer.readi32(TileHead, TileOff))
				buffer.writei32(TileHead, TileOff, NextBin)
				NextBin += 1
			end
			CurE0 += TileStepX0
			CurE1 += TileStepX1
			CurE2 += TileStepX2
		end
		RowE0 += TileStepY0
		RowE1 += TileStepY1
		RowE2 += TileStepY2
	end
	return NextBin
end

-- Functions --
-- ============================================================================
-- 1. REVERSE TILE BINNING
-- ============================================================================

--[=[
	Bins untextured triangles in reverse order into `TileHead` / `BinEntries` and optionally
	accumulates per-row workload diffs into `BandWorkDiff`.
	@param StreamBuf buffer -- Staged untextured triangle stream.
	@param ByteCount number -- Active byte length of `StreamBuf`.
	@param TilesX number -- Tile grid width.
	@param BandTilesY number -- Worker band tile grid height.
	@param BandStartY number -- Inclusive band start scanline.
	@param BandEndY number -- Inclusive band end scanline.
	@param ActiveWidth number -- Active frame width in pixels.
	@param BinCursor number -- Starting bin entry cursor.
	@param BandWorkDiff buffer? -- Optional `(BandHeight + 1) * 4` byte work difference array.
	@return number -- Updated bin entry cursor.
]=]
function TileBinningHelper.BinUntexturedReverse(
	StreamBuf: buffer,
	ByteCount: number,
	TilesX: number,
	BandTilesY: number,
	BandStartY: number,
	BandEndY: number,
	ActiveWidth: number,
	BinCursor: number,
	BandWorkDiff: buffer?
): number
	const MaxXLimit = ActiveWidth - 1 :: number
	local NextBin = BinCursor :: number
	local NextSetup = 0 :: number
	local ReadOff = ByteCount - UNTEXTURED_STRIDE :: number

	while ReadOff >= 0 do
		const V0X, V0Y = buffer.readi16(StreamBuf, ReadOff), buffer.readi16(StreamBuf, ReadOff + 2)
		const V1X, V1Y = buffer.readi16(StreamBuf, ReadOff + 8), buffer.readi16(StreamBuf, ReadOff + 10)
		const V2X, V2Y = buffer.readi16(StreamBuf, ReadOff + 16), buffer.readi16(StreamBuf, ReadOff + 18)

		const TriMinX, TriMaxX = math.min(V0X, V1X, V2X), math.max(V0X, V1X, V2X)
		const TriMinY, TriMaxY = math.min(V0Y, V1Y, V2Y), math.max(V0Y, V1Y, V2Y)
		const MinX, MaxX = math.max(0, TriMinX), math.min(MaxXLimit, TriMaxX)
		const MinY, MaxY = math.max(BandStartY, TriMinY), math.min(BandEndY, TriMaxY)

		if MinX > MaxX or MinY > MaxY then
			ReadOff -= UNTEXTURED_STRIDE
			continue
		end

		if BandWorkDiff ~= nil then
			const Cost = math.floor((MaxX - MinX + 1) * 0.5 * UNTEX_SPAN_WEIGHT + UNTEX_BASE_COST) :: number
			const SOff, EOff = (MinY - BandStartY) * 4, (MaxY - BandStartY + 1) * 4
			buffer.writei32(BandWorkDiff, SOff, buffer.readi32(BandWorkDiff, SOff) + Cost)
			buffer.writei32(BandWorkDiff, EOff, buffer.readi32(BandWorkDiff, EOff) - Cost)
		end
		const TxMin, TxMax = MinX // TILE_SIZE, MaxX // TILE_SIZE
		const TyMin = (MinY - BandStartY) // TILE_SIZE :: number
		const TyMax = math.min(BandTilesY - 1, (MaxY - BandStartY) // TILE_SIZE) :: number
		const IsMultiTile = (TxMax > TxMin or TyMax > TyMin) :: boolean

		local PackedRef = ReadOff :: number
		const E0StepX, E1StepX, E2StepX = V2Y - V1Y, V0Y - V2Y, V1Y - V0Y
		const E0StepY, E1StepY, E2StepY = V1X - V2X, V2X - V0X, V0X - V1X

		if IsMultiTile and NextSetup < MAX_SETUP_UNTEX and TriMinX >= -16000 and TriMaxX <= 16000 and TriMinY >= -16000 and TriMaxY <= 16000 then
			const SOff = NextSetup * SETUP_UNTEX_STRIDE :: number
			const SInvZ0 = buffer.readf32(StreamBuf, ReadOff + 4) :: number
			const SInvZ1 = buffer.readf32(StreamBuf, ReadOff + 12) :: number
			const SInvZ2 = buffer.readf32(StreamBuf, ReadOff + 20) :: number
			const Area = (V2X - V0X) * (V1Y - V0Y) - (V2Y - V0Y) * (V1X - V0X) :: number
			buffer.writei32(SetupUntexBuf, SOff, E0StepX)
			buffer.writei32(SetupUntexBuf, SOff + 4, E1StepX)
			buffer.writei32(SetupUntexBuf, SOff + 8, E2StepX)
			buffer.writei32(SetupUntexBuf, SOff + 12, E0StepY)
			buffer.writei32(SetupUntexBuf, SOff + 16, E1StepY)
			buffer.writei32(SetupUntexBuf, SOff + 20, E2StepY)
			buffer.writei32(SetupUntexBuf, SOff + 24, -V1X * E0StepX - V1Y * E0StepY)
			buffer.writei32(SetupUntexBuf, SOff + 28, -V2X * E1StepX - V2Y * E1StepY)
			buffer.writei32(SetupUntexBuf, SOff + 32, -V0X * E2StepX - V0Y * E2StepY)
			buffer.writei16(SetupUntexBuf, SOff + 36, V0X)
			buffer.writei16(SetupUntexBuf, SOff + 38, V0Y)
			buffer.writei16(SetupUntexBuf, SOff + 40, TriMinX)
			buffer.writei16(SetupUntexBuf, SOff + 42, TriMaxX)
			buffer.writei16(SetupUntexBuf, SOff + 44, TriMinY)
			buffer.writei16(SetupUntexBuf, SOff + 46, TriMaxY)
			buffer.writeu32(SetupUntexBuf, SOff + 48, buffer.readu32(StreamBuf, ReadOff + 24))
			buffer.writef64(SetupUntexBuf, SOff + 56, Area * SInvZ0)
			buffer.writef64(SetupUntexBuf, SOff + 64, E0StepX * SInvZ0 + E1StepX * SInvZ1 + E2StepX * SInvZ2)
			buffer.writef64(SetupUntexBuf, SOff + 72, E0StepY * SInvZ0 + E1StepY * SInvZ1 + E2StepY * SInvZ2)
			PackedRef = bit32.bor(SETUP_FLAG_BIT, SOff)
			NextSetup += 1
		end

		NextBin = linkTriangleToTiles(
			TxMin, TxMax, TyMin, TyMax, TilesX, BandStartY,
			V0X, V0Y, V1X, V1Y, V2X, V2Y,
			E0StepX, E1StepX, E2StepX, E0StepY, E1StepY, E2StepY,
			PackedRef, NextBin
		)
		if NextBin >= MAX_BIN_ENTRIES then
			return NextBin
		end

		ReadOff -= UNTEXTURED_STRIDE
	end

	return NextBin
end

--[=[
	Bins textured triangles in reverse order into `TileHead` / `BinEntries` and optionally
	accumulates per-row workload diffs into `BandWorkDiff`.
	@param StreamBuf buffer -- Staged textured triangle stream.
	@param ByteCount number -- Active byte length of `StreamBuf`.
	@param TexW number -- Texture width in texels.
	@param TexH number -- Texture height in texels.
	@param TilesX number -- Tile grid width.
	@param BandTilesY number -- Worker band tile grid height.
	@param BandStartY number -- Inclusive band start scanline.
	@param BandEndY number -- Inclusive band end scanline.
	@param ActiveWidth number -- Active frame width in pixels.
	@param BinCursor number -- Starting bin entry cursor.
	@param BandWorkDiff buffer? -- Optional `(BandHeight + 1) * 4` byte work difference array.
	@return number -- Updated bin entry cursor.
]=]
function TileBinningHelper.BinTexturedReverse(
	StreamBuf: buffer,
	ByteCount: number,
	TexW: number,
	TexH: number,
	TilesX: number,
	BandTilesY: number,
	BandStartY: number,
	BandEndY: number,
	ActiveWidth: number,
	BinCursor: number,
	BandWorkDiff: buffer?
): number
	const MaxXLimit = ActiveWidth - 1 :: number
	local NextBin = BinCursor :: number
	local NextSetup = 0 :: number
	local ReadOff = ByteCount - TEXTURED_STRIDE :: number

	while ReadOff >= 0 do
		const V0X, V0Y = buffer.readi16(StreamBuf, ReadOff), buffer.readi16(StreamBuf, ReadOff + 2)
		const V1X, V1Y = buffer.readi16(StreamBuf, ReadOff + 16), buffer.readi16(StreamBuf, ReadOff + 18)
		const V2X, V2Y = buffer.readi16(StreamBuf, ReadOff + 32), buffer.readi16(StreamBuf, ReadOff + 34)

		const TriMinX, TriMaxX = math.min(V0X, V1X, V2X), math.max(V0X, V1X, V2X)
		const TriMinY, TriMaxY = math.min(V0Y, V1Y, V2Y), math.max(V0Y, V1Y, V2Y)
		const MinX, MaxX = math.max(0, TriMinX), math.min(MaxXLimit, TriMaxX)
		const MinY, MaxY = math.max(BandStartY, TriMinY), math.min(BandEndY, TriMaxY)

		if MinX > MaxX or MinY > MaxY then
			ReadOff -= TEXTURED_STRIDE
			continue
		end

		if BandWorkDiff ~= nil then
			const Cost = math.floor((MaxX - MinX + 1) * 0.5 * TEX_SPAN_WEIGHT + TEX_BASE_COST) :: number
			const SOff, EOff = (MinY - BandStartY) * 4, (MaxY - BandStartY + 1) * 4
			buffer.writei32(BandWorkDiff, SOff, buffer.readi32(BandWorkDiff, SOff) + Cost)
			buffer.writei32(BandWorkDiff, EOff, buffer.readi32(BandWorkDiff, EOff) - Cost)
		end
		const TxMin, TxMax = MinX // TILE_SIZE, MaxX // TILE_SIZE
		const TyMin = (MinY - BandStartY) // TILE_SIZE :: number
		const TyMax = math.min(BandTilesY - 1, (MaxY - BandStartY) // TILE_SIZE) :: number
		const IsMultiTile = (TxMax > TxMin or TyMax > TyMin) :: boolean

		local PackedRef = bit32.bor(TEXTURED_FLAG_BIT, ReadOff) :: number
		const E0StepX, E1StepX, E2StepX = V2Y - V1Y, V0Y - V2Y, V1Y - V0Y
		const E0StepY, E1StepY, E2StepY = V1X - V2X, V2X - V0X, V0X - V1X

		if IsMultiTile and NextSetup < MAX_SETUP_TEX and TriMinX >= -16000 and TriMaxX <= 16000 and TriMinY >= -16000 and TriMaxY <= 16000 then
			const SOff = NextSetup * SETUP_TEX_STRIDE :: number
			const SInvZ0 = buffer.readf32(StreamBuf, ReadOff + 4) :: number
			const SU0, SV0 = buffer.readf32(StreamBuf, ReadOff + 8) * TexW, buffer.readf32(StreamBuf, ReadOff + 12) * TexH
			const SInvZ1 = buffer.readf32(StreamBuf, ReadOff + 20) :: number
			const SU1, SV1 = buffer.readf32(StreamBuf, ReadOff + 24) * TexW, buffer.readf32(StreamBuf, ReadOff + 28) * TexH
			const SInvZ2 = buffer.readf32(StreamBuf, ReadOff + 36) :: number
			const SU2, SV2 = buffer.readf32(StreamBuf, ReadOff + 40) * TexW, buffer.readf32(StreamBuf, ReadOff + 44) * TexH
			const Area = (V2X - V0X) * (V1Y - V0Y) - (V2Y - V0Y) * (V1X - V0X) :: number
			buffer.writei32(SetupTexBuf, SOff, E0StepX)
			buffer.writei32(SetupTexBuf, SOff + 4, E1StepX)
			buffer.writei32(SetupTexBuf, SOff + 8, E2StepX)
			buffer.writei32(SetupTexBuf, SOff + 12, E0StepY)
			buffer.writei32(SetupTexBuf, SOff + 16, E1StepY)
			buffer.writei32(SetupTexBuf, SOff + 20, E2StepY)
			buffer.writei32(SetupTexBuf, SOff + 24, -V1X * E0StepX - V1Y * E0StepY)
			buffer.writei32(SetupTexBuf, SOff + 28, -V2X * E1StepX - V2Y * E1StepY)
			buffer.writei32(SetupTexBuf, SOff + 32, -V0X * E2StepX - V0Y * E2StepY)
			buffer.writei16(SetupTexBuf, SOff + 36, V0X)
			buffer.writei16(SetupTexBuf, SOff + 38, V0Y)
			buffer.writei16(SetupTexBuf, SOff + 40, TriMinX)
			buffer.writei16(SetupTexBuf, SOff + 42, TriMaxX)
			buffer.writei16(SetupTexBuf, SOff + 44, TriMinY)
			buffer.writei16(SetupTexBuf, SOff + 46, TriMaxY)
			buffer.writeu32(SetupTexBuf, SOff + 48, buffer.readu32(StreamBuf, ReadOff + 48))
			buffer.writeu32(SetupTexBuf, SOff + 52, buffer.readu32(StreamBuf, ReadOff + 52))
			buffer.writef64(SetupTexBuf, SOff + 56, Area * SInvZ0)
			buffer.writef64(SetupTexBuf, SOff + 64, E0StepX * SInvZ0 + E1StepX * SInvZ1 + E2StepX * SInvZ2)
			buffer.writef64(SetupTexBuf, SOff + 72, E0StepY * SInvZ0 + E1StepY * SInvZ1 + E2StepY * SInvZ2)
			buffer.writef64(SetupTexBuf, SOff + 80, Area * SU0)
			buffer.writef64(SetupTexBuf, SOff + 88, E0StepX * SU0 + E1StepX * SU1 + E2StepX * SU2)
			buffer.writef64(SetupTexBuf, SOff + 96, E0StepY * SU0 + E1StepY * SU1 + E2StepY * SU2)
			buffer.writef64(SetupTexBuf, SOff + 104, Area * SV0)
			buffer.writef64(SetupTexBuf, SOff + 112, E0StepX * SV0 + E1StepX * SV1 + E2StepX * SV2)
			buffer.writef64(SetupTexBuf, SOff + 120, E0StepY * SV0 + E1StepY * SV1 + E2StepY * SV2)
			PackedRef = bit32.bor(TEXTURED_FLAG_BIT, SETUP_FLAG_BIT, SOff)
			NextSetup += 1
		end

		NextBin = linkTriangleToTiles(
			TxMin, TxMax, TyMin, TyMax, TilesX, BandStartY,
			V0X, V0Y, V1X, V1Y, V2X, V2Y,
			E0StepX, E1StepX, E2StepX, E0StepY, E1StepY, E2StepY,
			PackedRef, NextBin
		)
		if NextBin >= MAX_BIN_ENTRIES then
			return NextBin
		end

		ReadOff -= TEXTURED_STRIDE
	end

	return NextBin
end

return TileBinningHelper
