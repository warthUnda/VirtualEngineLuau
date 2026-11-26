--!strict
--!native
--!optimize 2

--[=[
	@class TileRasterizerMath
	Unified 2D L1-tile binner (reverse head-prepend with interleaved bin entries and multi-tile
	gradient setup cache), clock-LRU pre-shaded texture cache with small-triangle inline shading,
	conservative + lazy diagonal Hi-Z occlusion rasterizer, and hoisted 4x-unrolled span drawers.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Libraries --
const SystemsConfigs = require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("SystemsConfigs"))
const BufferHelper = require(script.Parent:WaitForChild("BufferHelper"))

-- Configs --
const TILE_SIZE = (SystemsConfigs.RasterTileSize or 16) :: number
const TILE_MAX_DELTA = TILE_SIZE - 1 :: number
const UNTEXTURED_STRIDE = (SystemsConfigs.UntexturedBufferLayoutSize or 32) :: number
const TEXTURED_STRIDE = (SystemsConfigs.RenderBufferLayoutSize or 64) :: number
const MAX_WIDTH = SystemsConfigs.RenderWidth :: number
const MAX_HEIGHT = SystemsConfigs.RenderHeight :: number
const MAX_TILES = math.ceil(MAX_WIDTH / TILE_SIZE) * math.ceil(MAX_HEIGHT / TILE_SIZE) :: number
const MAX_BIN_ENTRIES = (SystemsConfigs.MaxTileBinEntries or 262144) :: number
const TEXTURED_FLAG_BIT = 0x80000000 :: number
const SETUP_FLAG_BIT = 0x40000000 :: number
const OFFSET_VALUE_MASK = 0x3FFFFFFF :: number
const SETUP_UNTEX_STRIDE = 80 :: number
const SETUP_TEX_STRIDE = 128 :: number
const MAX_SETUP_UNTEX = 8192 :: number
const MAX_SETUP_TEX = 4096 :: number
const SMALL_INLINE_SHADE_PIXELS = 128 :: number
const CACHE_SLOT_COUNT = (SystemsConfigs.ShadedTextureCacheSlots or 16) :: number
const DEFAULT_TEX_SIZE = (SystemsConfigs.TextureSize or 64) :: number
const MAX_TEX_SLOT_BYTES = (SystemsConfigs.ShadedTextureSlotBytes or (DEFAULT_TEX_SIZE * DEFAULT_TEX_SIZE * 4)) :: number
const SPAN_FAR_CHUNK = (SystemsConfigs.SpanFarSubdivisionPixels or 16) :: number
const SPAN_NEAR_CHUNK = (SystemsConfigs.SpanNearSubdivisionPixels or 8) :: number
const SPAN_SLOPE_THRESHOLD = (SystemsConfigs.SpanPerspectiveSlopeThreshold or 0.15) :: number
const INV_SPAN_FAR_CHUNK = (1 / SPAN_FAR_CHUNK) :: number
const INV_SPAN_NEAR_CHUNK = (1 / SPAN_NEAR_CHUNK) :: number
const MAX_SPAN_CHUNK = math.max(SPAN_FAR_CHUNK, SPAN_NEAR_CHUNK) :: number

const CLEAR_R = SystemsConfigs.ClearColorR :: number
const CLEAR_G = SystemsConfigs.ClearColorG :: number
const CLEAR_B = SystemsConfigs.ClearColorB :: number
const PACKED_CLEAR_COLOR = bit32.bor(CLEAR_R, bit32.lshift(CLEAR_G, 8), bit32.lshift(CLEAR_B, 16), 0xFF000000) :: number

export type BandRenderInput = {
	UntexBuf: buffer,
	UntexBytes: number,
	TexBuf: buffer,
	TexBytes: number,
	TextureBuffers: { [number]: buffer },
	TextureWidth: number,
	TextureHeight: number,
	ActiveWidth: number,
	ActiveHeight: number,
	BandPixelBuf: buffer,
	BandStartY: number,
	BandEndY: number,
}

export type SpanDrawInput = {
	StartOffset: number,
	EndOffset: number,
	StartInvZ: number,
	StartUOverZ: number,
	StartVOverZ: number,
	InvZStepX: number,
	UOverZStepX: number,
	VOverZStepX: number,
	ShadedTex: buffer,
	TexW: number,
	TexH: number,
	TexWMask: number,
	TexHMask: number,
	SkipZTest: boolean,
	SkipZWrite: boolean,
	PixelBuf: buffer,
	ZBuf: buffer,
}

export type TileTriInput = {
	TileW: number,
	TileH: number,
	FullCover: boolean,
	SkipZTest: boolean,
	SkipZWrite: boolean,
	E0: number,
	E1: number,
	E2: number,
	E0StepX: number,
	E1StepX: number,
	E2StepX: number,
	E0StepY: number,
	E1StepY: number,
	E2StepY: number,
	SInvZ0: number,
	SInvZ1: number,
	SInvZ2: number,
	InvZOrigin: number,
	InvZStepX: number,
	InvZStepY: number,
	RowMin: number?,
	RowMax: number?,
	ColMin: number?,
	ColMax: number?,
	PackedColor: number,
	TilePixelBuf: buffer,
	TileZBuf: buffer,
	SU0: number?,
	SV0: number?,
	SU1: number?,
	SV1: number?,
	SU2: number?,
	SV2: number?,
	ActiveTex: buffer?,
	TexWidth: number?,
	TexWMask: number?,
	TexHMask: number?,
}

-- Variables --
local ClockHand = 1 :: number
local LastHitSlot = 1 :: number

-- Buffers
const TilePixelBuf = buffer.create(TILE_SIZE * TILE_SIZE * 4) :: buffer
const TileZBuf = buffer.create(TILE_SIZE * TILE_SIZE * 4) :: buffer
const TileClearTemplate = buffer.create(TILE_SIZE * TILE_SIZE * 4) :: buffer
const TileHead = buffer.create(MAX_TILES * 4) :: buffer
const BinEntries = buffer.create(MAX_BIN_ENTRIES * 8) :: buffer
const SetupUntexBuf = buffer.create(MAX_SETUP_UNTEX * SETUP_UNTEX_STRIDE) :: buffer
const SetupTexBuf = buffer.create(MAX_SETUP_TEX * SETUP_TEX_STRIDE) :: buffer
const InvStepsBuf = buffer.create((MAX_SPAN_CHUNK + 1) * 8) :: buffer

for ClearIdx = 0, TILE_SIZE * TILE_SIZE * 4 - 4, 4 do
	buffer.writeu32(TileClearTemplate, ClearIdx, PACKED_CLEAR_COLOR)
end
for StepCount = 1, MAX_SPAN_CHUNK do
	buffer.writef64(InvStepsBuf, StepCount * 8, 1 / StepCount)
end

-- Tables --
const CachedSourceBufs = table.create(CACHE_SLOT_COUNT) :: { buffer? }
const CachedShadeKeys = table.create(CACHE_SLOT_COUNT, -1) :: { number }
const CachedByteLens = table.create(CACHE_SLOT_COUNT, 0) :: { number }
const CachedRefBits = table.create(CACHE_SLOT_COUNT, 0) :: { number }
const CachedShadedBufs = table.create(CACHE_SLOT_COUNT) :: { buffer }
for SlotIdx = 1, CACHE_SLOT_COUNT do
	CachedShadedBufs[SlotIdx] = buffer.create(MAX_TEX_SLOT_BYTES)
end

local TileRasterizerMath = {
	TileSize = TILE_SIZE,
	UntexturedStride = UNTEXTURED_STRIDE,
	TexturedStride = TEXTURED_STRIDE,
}

-- Local Functions --

local function computePartialEdgeSteppers(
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
		if not HasL0 then LX0, LStep0, HasL0 = XV, XS, true else LX1, LStep1 = XV, XS end
	elseif E1SX < 0 then
		const Inv = 1 / E1SX :: number
		const XV, XS = -(E1 + RowStart * E1SY) * Inv + 1e-9, -E1SY * Inv
		if not HasR0 then RX0, RStep0, HasR0 = XV, XS, true else RX1, RStep1 = XV, XS end
	end

	if E2SX > 0 then
		const Inv = 1 / E2SX :: number
		const XV, XS = -(E2 + RowStart * E2SY) * Inv - 1e-9, -E2SY * Inv
		if not HasL0 then LX0, LStep0 = XV, XS else LX1, LStep1 = XV, XS end
	elseif E2SX < 0 then
		const Inv = 1 / E2SX :: number
		const XV, XS = -(E2 + RowStart * E2SY) * Inv + 1e-9, -E2SY * Inv
		if not HasR0 then RX0, RStep0 = XV, XS else RX1, RStep1 = XV, XS end
	end

	return LX0, LStep0, LX1, LStep1, RX0, RStep0, RX1, RStep1
end

local function clampHorizontalRowBounds(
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
			const Lim = RowStart + EVal // -E0SY :: number
			if Lim < RowEnd then RowEnd = Lim end
		end
	end
	if E1SX == 0 then
		const EVal = E1 + RowStart * E1SY :: number
		if EVal < 0 and E1SY <= 0 then
			return 1, 0
		elseif EVal < 0 and E1SY > 0 then
			RowStart += (-EVal + E1SY - 1) // E1SY
		elseif E1SY < 0 then
			const Lim = RowStart + EVal // -E1SY :: number
			if Lim < RowEnd then RowEnd = Lim end
		end
	end
	if E2SX == 0 then
		const EVal = E2 + RowStart * E2SY :: number
		if EVal < 0 and E2SY <= 0 then
			return 1, 0
		elseif EVal < 0 and E2SY > 0 then
			RowStart += (-EVal + E2SY - 1) // E2SY
		elseif E2SY < 0 then
			const Lim = RowStart + EVal // -E2SY :: number
			if Lim < RowEnd then RowEnd = Lim end
		end
	end
	return RowStart, RowEnd
end

local function findCachedShadedTexture(ActiveTex: buffer, ShadeKey: number, TotalBytes: number): buffer?
	if
		CachedSourceBufs[LastHitSlot] == ActiveTex
		and CachedShadeKeys[LastHitSlot] == ShadeKey
		and CachedByteLens[LastHitSlot] == TotalBytes
	then
		CachedRefBits[LastHitSlot] = 1
		return CachedShadedBufs[LastHitSlot]
	end

	for SlotIdx = 1, CACHE_SLOT_COUNT do
		if
			CachedSourceBufs[SlotIdx] == ActiveTex
			and CachedShadeKeys[SlotIdx] == ShadeKey
			and CachedByteLens[SlotIdx] == TotalBytes
		then
			LastHitSlot = SlotIdx
			CachedRefBits[SlotIdx] = 1
			return CachedShadedBufs[SlotIdx]
		end
	end
	return nil
end

local function binUntexturedReverse(
	StreamBuf: buffer,
	ByteCount: number,
	TilesX: number,
	BandTilesY: number,
	BandStartY: number,
	BandEndY: number,
	ActiveWidth: number,
	BinCursor: number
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

		if MinX <= MaxX and MinY <= MaxY then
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

			if TxMax > TxMin and TyMax > TyMin then
				const StartTileX = TxMin * TILE_SIZE :: number
				const StartTileY = BandStartY + TyMin * TILE_SIZE :: number
				const C0 = (if E0StepX > 0 then TILE_MAX_DELTA * E0StepX else 0) + (if E0StepY > 0 then TILE_MAX_DELTA * E0StepY else 0) :: number
				const C1 = (if E1StepX > 0 then TILE_MAX_DELTA * E1StepX else 0) + (if E1StepY > 0 then TILE_MAX_DELTA * E1StepY else 0) :: number
				const C2 = (if E2StepX > 0 then TILE_MAX_DELTA * E2StepX else 0) + (if E2StepY > 0 then TILE_MAX_DELTA * E2StepY else 0) :: number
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
							if NextBin >= MAX_BIN_ENTRIES then return NextBin end
							const TileOff = (RowTileBase + Tx) * 4 :: number
							const EntryOff = NextBin * 8 :: number
							buffer.writeu32(BinEntries, EntryOff, PackedRef)
							buffer.writei32(BinEntries, EntryOff + 4, buffer.readi32(TileHead, TileOff))
							buffer.writei32(TileHead, TileOff, NextBin)
							NextBin += 1
						end
						CurE0 += TileStepX0; CurE1 += TileStepX1; CurE2 += TileStepX2
					end
					RowE0 += TileStepY0; RowE1 += TileStepY1; RowE2 += TileStepY2
				end
			else
				for Ty = TyMin, TyMax do
					const RowTileBase = Ty * TilesX :: number
					for Tx = TxMin, TxMax do
						if NextBin >= MAX_BIN_ENTRIES then return NextBin end
						const TileOff = (RowTileBase + Tx) * 4 :: number
						const EntryOff = NextBin * 8 :: number
						buffer.writeu32(BinEntries, EntryOff, PackedRef)
						buffer.writei32(BinEntries, EntryOff + 4, buffer.readi32(TileHead, TileOff))
						buffer.writei32(TileHead, TileOff, NextBin)
						NextBin += 1
					end
				end
			end
		end

		ReadOff -= UNTEXTURED_STRIDE
	end

	return NextBin
end

local function binTexturedReverse(
	StreamBuf: buffer,
	ByteCount: number,
	TexW: number,
	TexH: number,
	TilesX: number,
	BandTilesY: number,
	BandStartY: number,
	BandEndY: number,
	ActiveWidth: number,
	BinCursor: number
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

		if MinX <= MaxX and MinY <= MaxY then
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

			if TxMax > TxMin and TyMax > TyMin then
				const StartTileX = TxMin * TILE_SIZE :: number
				const StartTileY = BandStartY + TyMin * TILE_SIZE :: number
				const C0 = (if E0StepX > 0 then TILE_MAX_DELTA * E0StepX else 0) + (if E0StepY > 0 then TILE_MAX_DELTA * E0StepY else 0) :: number
				const C1 = (if E1StepX > 0 then TILE_MAX_DELTA * E1StepX else 0) + (if E1StepY > 0 then TILE_MAX_DELTA * E1StepY else 0) :: number
				const C2 = (if E2StepX > 0 then TILE_MAX_DELTA * E2StepX else 0) + (if E2StepY > 0 then TILE_MAX_DELTA * E2StepY else 0) :: number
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
							if NextBin >= MAX_BIN_ENTRIES then return NextBin end
							const TileOff = (RowTileBase + Tx) * 4 :: number
							const EntryOff = NextBin * 8 :: number
							buffer.writeu32(BinEntries, EntryOff, PackedRef)
							buffer.writei32(BinEntries, EntryOff + 4, buffer.readi32(TileHead, TileOff))
							buffer.writei32(TileHead, TileOff, NextBin)
							NextBin += 1
						end
						CurE0 += TileStepX0; CurE1 += TileStepX1; CurE2 += TileStepX2
					end
					RowE0 += TileStepY0; RowE1 += TileStepY1; RowE2 += TileStepY2
				end
			else
				for Ty = TyMin, TyMax do
					const RowTileBase = Ty * TilesX :: number
					for Tx = TxMin, TxMax do
						if NextBin >= MAX_BIN_ENTRIES then return NextBin end
						const TileOff = (RowTileBase + Tx) * 4 :: number
						const EntryOff = NextBin * 8 :: number
						buffer.writeu32(BinEntries, EntryOff, PackedRef)
						buffer.writei32(BinEntries, EntryOff + 4, buffer.readi32(TileHead, TileOff))
						buffer.writei32(TileHead, TileOff, NextBin)
						NextBin += 1
					end
				end
			end
		end

		ReadOff -= TEXTURED_STRIDE
	end

	return NextBin
end

local function drawSpanPreShadedFast(
	StartOffset: number, EndOffset: number,
	StartInvZ: number, StartUOverZ: number, StartVOverZ: number,
	InvZStepX: number, UOverZStepX: number, VOverZStepX: number,
	ShadedTex: buffer, TexRowBytes: number, SafeMaxW: number, SafeMaxH: number,
	TexWMask: number, TexHMask: number, AbsZStepFar: number,
	SkipZTest: boolean, SkipZWrite: boolean,
	PixelBuf: buffer, ZBuf: buffer
)
	local BufferOffset = StartOffset :: number
	local CurInvZ = StartInvZ :: number
	local CurUOverZ = StartUOverZ :: number
	local CurVOverZ = StartVOverZ :: number
	const DepthStart = 1 / CurInvZ :: number
	local CurU = CurUOverZ * DepthStart :: number
	local CurV = CurVOverZ * DepthStart :: number

	while BufferOffset <= EndOffset do
		const Remaining = ((EndOffset - BufferOffset) // 4) + 1 :: number
		const MaxChunk = if AbsZStepFar > SPAN_SLOPE_THRESHOLD * math.abs(CurInvZ)
			then SPAN_NEAR_CHUNK
			else SPAN_FAR_CHUNK :: number
		const IsInterior = Remaining > MaxChunk :: boolean
		const Chunk = if IsInterior then MaxChunk else Remaining :: number

		local StepU, StepV = 0, 0
		local NextInvZ, NextUOverZ, NextVOverZ = CurInvZ, CurUOverZ, CurVOverZ
		local NextU, NextV, LastU, LastV = CurU, CurV, CurU, CurV

		if IsInterior then
			NextInvZ = CurInvZ + Chunk * InvZStepX
			NextUOverZ = CurUOverZ + Chunk * UOverZStepX
			NextVOverZ = CurVOverZ + Chunk * VOverZStepX
			const DepthEnd = 1 / NextInvZ :: number
			NextU, NextV = NextUOverZ * DepthEnd, NextVOverZ * DepthEnd
			const InvChunk = if Chunk == SPAN_FAR_CHUNK then INV_SPAN_FAR_CHUNK else INV_SPAN_NEAR_CHUNK :: number
			StepU, StepV = (NextU - CurU) * InvChunk, (NextV - CurV) * InvChunk
			LastU, LastV = NextU, NextV
		elseif Chunk > 1 then
			const EndSteps = Chunk - 1 :: number
			const EndDepth = 1 / (CurInvZ + EndSteps * InvZStepX) :: number
			const EndU = (CurUOverZ + EndSteps * UOverZStepX) * EndDepth :: number
			const EndV = (CurVOverZ + EndSteps * VOverZStepX) * EndDepth :: number
			const InvSteps = buffer.readf64(InvStepsBuf, EndSteps * 8) :: number
			StepU, StepV = (EndU - CurU) * InvSteps, (EndV - CurV) * InvSteps
			LastU, LastV = EndU, EndV
		end

		const InBounds = (
			CurU >= 1e-3 and LastU >= 1e-3 and CurU <= SafeMaxW and LastU <= SafeMaxW
			and CurV >= 1e-3 and LastV >= 1e-3 and CurV <= SafeMaxH and LastV <= SafeMaxH
		) :: boolean
		const ChunkEndOffset = BufferOffset + (Chunk - 1) * 4 :: number

		if SkipZTest and SkipZWrite and InBounds then
			local PxOff = BufferOffset :: number
			const UnrollLim = ChunkEndOffset - 12 :: number
			while PxOff <= UnrollLim do
				buffer.writeu32(PixelBuf, PxOff, buffer.readu32(ShadedTex, math.floor(CurV) * TexRowBytes + math.floor(CurU) * 4))
				CurU += StepU; CurV += StepV
				buffer.writeu32(PixelBuf, PxOff + 4, buffer.readu32(ShadedTex, math.floor(CurV) * TexRowBytes + math.floor(CurU) * 4))
				CurU += StepU; CurV += StepV
				buffer.writeu32(PixelBuf, PxOff + 8, buffer.readu32(ShadedTex, math.floor(CurV) * TexRowBytes + math.floor(CurU) * 4))
				CurU += StepU; CurV += StepV
				buffer.writeu32(PixelBuf, PxOff + 12, buffer.readu32(ShadedTex, math.floor(CurV) * TexRowBytes + math.floor(CurU) * 4))
				CurU += StepU; CurV += StepV
				PxOff += 16
			end
			while PxOff <= ChunkEndOffset do
				buffer.writeu32(PixelBuf, PxOff, buffer.readu32(ShadedTex, math.floor(CurV) * TexRowBytes + math.floor(CurU) * 4))
				CurU += StepU; CurV += StepV
				PxOff += 4
			end
		elseif SkipZTest and SkipZWrite then
			for PxOff = BufferOffset, ChunkEndOffset, 4 do
				const TexX, TexY = math.clamp(math.floor(CurU), 0, TexWMask), math.clamp(math.floor(CurV), 0, TexHMask)
				buffer.writeu32(PixelBuf, PxOff, buffer.readu32(ShadedTex, TexY * TexRowBytes + TexX * 4))
				CurU += StepU; CurV += StepV
			end
		elseif SkipZTest and InBounds then
			for PxOff = BufferOffset, ChunkEndOffset, 4 do
				buffer.writef32(ZBuf, PxOff, CurInvZ)
				buffer.writeu32(PixelBuf, PxOff, buffer.readu32(ShadedTex, math.floor(CurV) * TexRowBytes + math.floor(CurU) * 4))
				CurInvZ += InvZStepX; CurU += StepU; CurV += StepV
			end
		elseif SkipZTest then
			for PxOff = BufferOffset, ChunkEndOffset, 4 do
				buffer.writef32(ZBuf, PxOff, CurInvZ)
				const TexX, TexY = math.clamp(math.floor(CurU), 0, TexWMask), math.clamp(math.floor(CurV), 0, TexHMask)
				buffer.writeu32(PixelBuf, PxOff, buffer.readu32(ShadedTex, TexY * TexRowBytes + TexX * 4))
				CurInvZ += InvZStepX; CurU += StepU; CurV += StepV
			end
		elseif SkipZWrite and InBounds then
			for PxOff = BufferOffset, ChunkEndOffset, 4 do
				if CurInvZ > buffer.readf32(ZBuf, PxOff) then
					buffer.writeu32(PixelBuf, PxOff, buffer.readu32(ShadedTex, math.floor(CurV) * TexRowBytes + math.floor(CurU) * 4))
				end
				CurInvZ += InvZStepX; CurU += StepU; CurV += StepV
			end
		elseif InBounds then
			for PxOff = BufferOffset, ChunkEndOffset, 4 do
				if CurInvZ > buffer.readf32(ZBuf, PxOff) then
					buffer.writef32(ZBuf, PxOff, CurInvZ)
					buffer.writeu32(PixelBuf, PxOff, buffer.readu32(ShadedTex, math.floor(CurV) * TexRowBytes + math.floor(CurU) * 4))
				end
				CurInvZ += InvZStepX; CurU += StepU; CurV += StepV
			end
		else
			for PxOff = BufferOffset, ChunkEndOffset, 4 do
				if CurInvZ > buffer.readf32(ZBuf, PxOff) then
					if not SkipZWrite then buffer.writef32(ZBuf, PxOff, CurInvZ) end
					const TexX, TexY = math.clamp(math.floor(CurU), 0, TexWMask), math.clamp(math.floor(CurV), 0, TexHMask)
					buffer.writeu32(PixelBuf, PxOff, buffer.readu32(ShadedTex, TexY * TexRowBytes + TexX * 4))
				end
				CurInvZ += InvZStepX; CurU += StepU; CurV += StepV
			end
		end

		BufferOffset = ChunkEndOffset + 4
		if IsInterior then
			CurInvZ, CurUOverZ, CurVOverZ, CurU, CurV = NextInvZ, NextUOverZ, NextVOverZ, NextU, NextV
		end
	end
end

local function drawSpanInlineGrayShade(
	StartOffset: number, EndOffset: number,
	StartInvZ: number, StartUOverZ: number, StartVOverZ: number,
	InvZStepX: number, UOverZStepX: number, VOverZStepX: number,
	RawTex: buffer, ShadeMul: number, TexRowBytes: number,
	TexWMask: number, TexHMask: number, AbsZStepFar: number,
	SkipZTest: boolean, SkipZWrite: boolean,
	PixelBuf: buffer, ZBuf: buffer
)
	local BufferOffset = StartOffset :: number
	local CurInvZ = StartInvZ :: number
	local CurUOverZ = StartUOverZ :: number
	local CurVOverZ = StartVOverZ :: number
	const DepthStart = 1 / CurInvZ :: number
	local CurU = CurUOverZ * DepthStart :: number
	local CurV = CurVOverZ * DepthStart :: number
	const IsFullbright = (ShadeMul >= 256) :: boolean

	while BufferOffset <= EndOffset do
		const Remaining = ((EndOffset - BufferOffset) // 4) + 1 :: number
		const MaxChunk = if AbsZStepFar > SPAN_SLOPE_THRESHOLD * math.abs(CurInvZ)
			then SPAN_NEAR_CHUNK
			else SPAN_FAR_CHUNK :: number
		const IsInterior = Remaining > MaxChunk :: boolean
		const Chunk = if IsInterior then MaxChunk else Remaining :: number

		local StepU, StepV = 0, 0
		local NextInvZ, NextUOverZ, NextVOverZ = CurInvZ, CurUOverZ, CurVOverZ
		local NextU, NextV = CurU, CurV

		if IsInterior then
			NextInvZ = CurInvZ + Chunk * InvZStepX
			NextUOverZ = CurUOverZ + Chunk * UOverZStepX
			NextVOverZ = CurVOverZ + Chunk * VOverZStepX
			const DepthEnd = 1 / NextInvZ :: number
			NextU, NextV = NextUOverZ * DepthEnd, NextVOverZ * DepthEnd
			const InvChunk = if Chunk == SPAN_FAR_CHUNK then INV_SPAN_FAR_CHUNK else INV_SPAN_NEAR_CHUNK :: number
			StepU, StepV = (NextU - CurU) * InvChunk, (NextV - CurV) * InvChunk
		elseif Chunk > 1 then
			const EndSteps = Chunk - 1 :: number
			const EndDepth = 1 / (CurInvZ + EndSteps * InvZStepX) :: number
			const EndU = (CurUOverZ + EndSteps * UOverZStepX) * EndDepth :: number
			const EndV = (CurVOverZ + EndSteps * VOverZStepX) * EndDepth :: number
			const InvSteps = buffer.readf64(InvStepsBuf, EndSteps * 8) :: number
			StepU, StepV = (EndU - CurU) * InvSteps, (EndV - CurV) * InvSteps
		end

		const ChunkEndOffset = BufferOffset + (Chunk - 1) * 4 :: number
		for PxOff = BufferOffset, ChunkEndOffset, 4 do
			if SkipZTest or CurInvZ > buffer.readf32(ZBuf, PxOff) then
				if not SkipZWrite then buffer.writef32(ZBuf, PxOff, CurInvZ) end
				const TexX, TexY = math.clamp(math.floor(CurU), 0, TexWMask), math.clamp(math.floor(CurV), 0, TexHMask)
				const TexCol = buffer.readu32(RawTex, TexY * TexRowBytes + TexX * 4) :: number
				if IsFullbright then
					buffer.writeu32(PixelBuf, PxOff, bit32.bor(TexCol, 0xFF000000))
				else
					const OutRB = bit32.band(bit32.rshift(bit32.band(TexCol, 0x00FF00FF) * ShadeMul, 8), 0x00FF00FF) :: number
					const OutG = bit32.band(bit32.rshift(bit32.band(TexCol, 0x0000FF00) * ShadeMul, 8), 0x0000FF00) :: number
					buffer.writeu32(PixelBuf, PxOff, bit32.bor(OutRB, OutG, 0xFF000000))
				end
			end
			CurInvZ += InvZStepX; CurU += StepU; CurV += StepV
		end

		BufferOffset = ChunkEndOffset + 4
		if IsInterior then
			CurInvZ, CurUOverZ, CurVOverZ, CurU, CurV = NextInvZ, NextUOverZ, NextVOverZ, NextU, NextV
		end
	end
end

local function rasterizeTexturedFullCoverBilinear(
	TileW: number, TileH: number,
	InvZOrigin: number, InvZStepX: number, InvZStepY: number,
	UOrigin: number, UStepX: number, UStepY: number,
	VOrigin: number, VStepX: number, VStepY: number,
	ShadedTex: buffer, TexRowBytes: number, SafeMaxW: number, SafeMaxH: number,
	TexWMask: number, TexHMask: number,
	SkipZTest: boolean, SkipZWrite: boolean,
	TilePix: buffer, TileZ: buffer
): boolean
	const DxMax, DyMax = TileW - 1, TileH - 1
	if DxMax <= 0 or DyMax <= 0 then
		return false
	end

	const IZTL = InvZOrigin :: number
	const IZTR = InvZOrigin + DxMax * InvZStepX :: number
	const IZBL = InvZOrigin + DyMax * InvZStepY :: number
	const IZBR = IZBL + DxMax * InvZStepX :: number
	const MinIZ = math.min(IZTL, IZTR, IZBL, IZBR) :: number
	if MinIZ <= 1e-6 or (math.abs(InvZStepX * DxMax) + math.abs(InvZStepY * DyMax)) > SPAN_SLOPE_THRESHOLD * MinIZ then
		return false
	end

	const DTL, DTR, DBL, DBR = 1 / IZTL, 1 / IZTR, 1 / IZBL, 1 / IZBR
	const UTL, VTL = UOrigin * DTL, VOrigin * DTL
	const UTR, VTR = (UOrigin + DxMax * UStepX) * DTR, (VOrigin + DxMax * VStepX) * DTR
	const UBL, VBL = (UOrigin + DyMax * UStepY) * DBL, (VOrigin + DyMax * VStepY) * DBL
	const UBR, VBR = (UOrigin + DxMax * UStepX + DyMax * UStepY) * DBR, (VOrigin + DxMax * VStepX + DyMax * VStepY) * DBR

	const AllInBounds = (
		math.min(UTL, UTR, UBL, UBR) >= 1e-3 and math.max(UTL, UTR, UBL, UBR) <= SafeMaxW
		and math.min(VTL, VTR, VBL, VBR) >= 1e-3 and math.max(VTL, VTR, VBL, VBR) <= SafeMaxH
	) :: boolean

	const InvDx, InvDy = 1 / DxMax, 1 / DyMax
	const LUStepY, LVStepY = (UBL - UTL) * InvDy, (VBL - VTL) * InvDy
	const RUStepY, RVStepY = (UBR - UTR) * InvDy, (VBR - VTR) * InvDy
	const TileRowBytes = TileW * 4 :: number
	const EndDelta = DxMax * 4 :: number
	local LU, LV, RU, RV = UTL, VTL, UTR, VTR
	local RowInvZ = InvZOrigin :: number
	local TileRowOff = 0 :: number

	if SkipZTest and SkipZWrite and AllInBounds then
		for _ = 0, DyMax do
			local CurU, CurV = LU, LV
			const StepU, StepV = (RU - LU) * InvDx, (RV - LV) * InvDx
			local PxOff = TileRowOff :: number
			const RowEnd = TileRowOff + EndDelta :: number
			const UnrollLim = RowEnd - 12 :: number
			while PxOff <= UnrollLim do
				buffer.writeu32(TilePix, PxOff, buffer.readu32(ShadedTex, math.floor(CurV) * TexRowBytes + math.floor(CurU) * 4))
				CurU += StepU; CurV += StepV
				buffer.writeu32(TilePix, PxOff + 4, buffer.readu32(ShadedTex, math.floor(CurV) * TexRowBytes + math.floor(CurU) * 4))
				CurU += StepU; CurV += StepV
				buffer.writeu32(TilePix, PxOff + 8, buffer.readu32(ShadedTex, math.floor(CurV) * TexRowBytes + math.floor(CurU) * 4))
				CurU += StepU; CurV += StepV
				buffer.writeu32(TilePix, PxOff + 12, buffer.readu32(ShadedTex, math.floor(CurV) * TexRowBytes + math.floor(CurU) * 4))
				CurU += StepU; CurV += StepV
				PxOff += 16
			end
			while PxOff <= RowEnd do
				buffer.writeu32(TilePix, PxOff, buffer.readu32(ShadedTex, math.floor(CurV) * TexRowBytes + math.floor(CurU) * 4))
				CurU += StepU; CurV += StepV
				PxOff += 4
			end
			LU += LUStepY; LV += LVStepY; RU += RUStepY; RV += RVStepY
			TileRowOff += TileRowBytes
		end
		return true
	end

	if SkipZTest and SkipZWrite then
		for _ = 0, DyMax do
			local CurU, CurV = LU, LV
			const StepU, StepV = (RU - LU) * InvDx, (RV - LV) * InvDx
			for PxOff = TileRowOff, TileRowOff + EndDelta, 4 do
				const TX, TY = math.clamp(math.floor(CurU), 0, TexWMask), math.clamp(math.floor(CurV), 0, TexHMask)
				buffer.writeu32(TilePix, PxOff, buffer.readu32(ShadedTex, TY * TexRowBytes + TX * 4))
				CurU += StepU; CurV += StepV
			end
			LU += LUStepY; LV += LVStepY; RU += RUStepY; RV += RVStepY
			TileRowOff += TileRowBytes
		end
		return true
	end

	if SkipZTest and AllInBounds then
		for _ = 0, DyMax do
			local CurZ, CurU, CurV = RowInvZ, LU, LV
			const StepU, StepV = (RU - LU) * InvDx, (RV - LV) * InvDx
			for PxOff = TileRowOff, TileRowOff + EndDelta, 4 do
				buffer.writef32(TileZ, PxOff, CurZ)
				buffer.writeu32(TilePix, PxOff, buffer.readu32(ShadedTex, math.floor(CurV) * TexRowBytes + math.floor(CurU) * 4))
				CurZ += InvZStepX; CurU += StepU; CurV += StepV
			end
			LU += LUStepY; LV += LVStepY; RU += RUStepY; RV += RVStepY
			RowInvZ += InvZStepY; TileRowOff += TileRowBytes
		end
		return true
	end

	if SkipZTest then
		for _ = 0, DyMax do
			local CurZ, CurU, CurV = RowInvZ, LU, LV
			const StepU, StepV = (RU - LU) * InvDx, (RV - LV) * InvDx
			for PxOff = TileRowOff, TileRowOff + EndDelta, 4 do
				buffer.writef32(TileZ, PxOff, CurZ)
				const TX, TY = math.clamp(math.floor(CurU), 0, TexWMask), math.clamp(math.floor(CurV), 0, TexHMask)
				buffer.writeu32(TilePix, PxOff, buffer.readu32(ShadedTex, TY * TexRowBytes + TX * 4))
				CurZ += InvZStepX; CurU += StepU; CurV += StepV
			end
			LU += LUStepY; LV += LVStepY; RU += RUStepY; RV += RVStepY
			RowInvZ += InvZStepY; TileRowOff += TileRowBytes
		end
		return true
	end

	if AllInBounds then
		for _ = 0, DyMax do
			local CurZ, CurU, CurV = RowInvZ, LU, LV
			const StepU, StepV = (RU - LU) * InvDx, (RV - LV) * InvDx
			for PxOff = TileRowOff, TileRowOff + EndDelta, 4 do
				if CurZ > buffer.readf32(TileZ, PxOff) then
					if not SkipZWrite then buffer.writef32(TileZ, PxOff, CurZ) end
					buffer.writeu32(TilePix, PxOff, buffer.readu32(ShadedTex, math.floor(CurV) * TexRowBytes + math.floor(CurU) * 4))
				end
				CurZ += InvZStepX; CurU += StepU; CurV += StepV
			end
			LU += LUStepY; LV += LVStepY; RU += RUStepY; RV += RVStepY
			RowInvZ += InvZStepY; TileRowOff += TileRowBytes
		end
		return true
	end

	for _ = 0, DyMax do
		local CurZ, CurU, CurV = RowInvZ, LU, LV
		const StepU, StepV = (RU - LU) * InvDx, (RV - LV) * InvDx
		for PxOff = TileRowOff, TileRowOff + EndDelta, 4 do
			if CurZ > buffer.readf32(TileZ, PxOff) then
				if not SkipZWrite then buffer.writef32(TileZ, PxOff, CurZ) end
				const TX, TY = math.clamp(math.floor(CurU), 0, TexWMask), math.clamp(math.floor(CurV), 0, TexHMask)
				buffer.writeu32(TilePix, PxOff, buffer.readu32(ShadedTex, TY * TexRowBytes + TX * 4))
			end
			CurZ += InvZStepX; CurU += StepU; CurV += StepV
		end
		LU += LUStepY; LV += LVStepY; RU += RUStepY; RV += RVStepY
		RowInvZ += InvZStepY; TileRowOff += TileRowBytes
	end
	return true
end

local function rasterizeUntexturedTileImpl(
	TileW: number, TileH: number,
	FullCover: boolean, SkipZTest: boolean, SkipZWrite: boolean,
	E0: number, E1: number, E2: number,
	E0SX: number, E1SX: number, E2SX: number,
	E0SY: number, E1SY: number, E2SY: number,
	ZOrigin: number, InvZStepX: number, ZStepY: number,
	RowMinIn: number?, RowMaxIn: number?, ColMinIn: number?, ColMaxIn: number?,
	PackedColor: number, TilePix: buffer, TileZ: buffer
)
	const TileRowStride = TileW * 4 :: number
	const MaxOffsetX = TileW - 1 :: number

	if FullCover then
		if SkipZTest and SkipZWrite then
			const TotalBytes = TileH * TileRowStride :: number
			const UnrollLimit = TotalBytes - 16 :: number
			local Off = 0 :: number
			while Off <= UnrollLimit do
				buffer.writeu32(TilePix, Off, PackedColor)
				buffer.writeu32(TilePix, Off + 4, PackedColor)
				buffer.writeu32(TilePix, Off + 8, PackedColor)
				buffer.writeu32(TilePix, Off + 12, PackedColor)
				Off += 16
			end
			while Off < TotalBytes do
				buffer.writeu32(TilePix, Off, PackedColor)
				Off += 4
			end
			return
		end

		local RowInvZ = ZOrigin :: number
		local RowOffset = 0 :: number
		if SkipZTest then
			for _ = 0, TileH - 1 do
				local CurZ = RowInvZ :: number
				local Off = RowOffset :: number
				const RowEnd = RowOffset + MaxOffsetX * 4 :: number
				const UnrollLim = RowEnd - 12 :: number
				while Off <= UnrollLim do
					buffer.writef32(TileZ, Off, CurZ); buffer.writeu32(TilePix, Off, PackedColor); CurZ += InvZStepX
					buffer.writef32(TileZ, Off + 4, CurZ); buffer.writeu32(TilePix, Off + 4, PackedColor); CurZ += InvZStepX
					buffer.writef32(TileZ, Off + 8, CurZ); buffer.writeu32(TilePix, Off + 8, PackedColor); CurZ += InvZStepX
					buffer.writef32(TileZ, Off + 12, CurZ); buffer.writeu32(TilePix, Off + 12, PackedColor); CurZ += InvZStepX
					Off += 16
				end
				while Off <= RowEnd do
					buffer.writef32(TileZ, Off, CurZ); buffer.writeu32(TilePix, Off, PackedColor); CurZ += InvZStepX
					Off += 4
				end
				RowInvZ += ZStepY; RowOffset += TileRowStride
			end
			return
		end
		if SkipZWrite then
			for _ = 0, TileH - 1 do
				local CurZ = RowInvZ :: number
				for Off = RowOffset, RowOffset + MaxOffsetX * 4, 4 do
					if CurZ > buffer.readf32(TileZ, Off) then
						buffer.writeu32(TilePix, Off, PackedColor)
					end
					CurZ += InvZStepX
				end
				RowInvZ += ZStepY; RowOffset += TileRowStride
			end
			return
		end
		for _ = 0, TileH - 1 do
			local CurZ = RowInvZ :: number
			for Off = RowOffset, RowOffset + MaxOffsetX * 4, 4 do
				if CurZ > buffer.readf32(TileZ, Off) then
					buffer.writef32(TileZ, Off, CurZ)
					buffer.writeu32(TilePix, Off, PackedColor)
				end
				CurZ += InvZStepX
			end
			RowInvZ += ZStepY; RowOffset += TileRowStride
		end
		return
	end

	local RowStart = if RowMinIn ~= nil then RowMinIn else 0 :: number
	local RowEnd = if RowMaxIn ~= nil then RowMaxIn else (TileH - 1) :: number
	const ColMin = if ColMinIn ~= nil then ColMinIn else 0 :: number
	const ColMax = if ColMaxIn ~= nil then ColMaxIn else MaxOffsetX :: number
	if RowMinIn == nil then
		RowStart, RowEnd = clampHorizontalRowBounds(E0, E1, E2, E0SX, E1SX, E2SX, E0SY, E1SY, E2SY, RowStart, RowEnd)
		if RowStart > RowEnd then return end
	end

	local LX0, LStep0, LX1, LStep1, RX0, RStep0, RX1, RStep1 =
		computePartialEdgeSteppers(E0, E1, E2, E0SX, E1SX, E2SX, E0SY, E1SY, E2SY, RowStart, ColMin, ColMax)
	local RowOffset = RowStart * TileRowStride :: number
	local RowInvZ = ZOrigin + RowStart * ZStepY :: number

	if SkipZTest and SkipZWrite then
		for _ = RowStart, RowEnd do
			const SpanS = math.max(ColMin, math.ceil(if LX0 > LX1 then LX0 else LX1)) :: number
			const SpanE = math.min(ColMax, math.floor(if RX0 < RX1 then RX0 else RX1)) :: number
			if SpanS <= SpanE then
				for Off = RowOffset + SpanS * 4, RowOffset + SpanE * 4, 4 do
					buffer.writeu32(TilePix, Off, PackedColor)
				end
			end
			LX0 += LStep0; LX1 += LStep1; RX0 += RStep0; RX1 += RStep1
			RowOffset += TileRowStride
		end
		return
	end

	if SkipZTest then
		for _ = RowStart, RowEnd do
			const SpanS = math.max(ColMin, math.ceil(if LX0 > LX1 then LX0 else LX1)) :: number
			const SpanE = math.min(ColMax, math.floor(if RX0 < RX1 then RX0 else RX1)) :: number
			if SpanS <= SpanE then
				local CurZ = RowInvZ + SpanS * InvZStepX :: number
				for Off = RowOffset + SpanS * 4, RowOffset + SpanE * 4, 4 do
					buffer.writef32(TileZ, Off, CurZ)
					buffer.writeu32(TilePix, Off, PackedColor)
					CurZ += InvZStepX
				end
			end
			LX0 += LStep0; LX1 += LStep1; RX0 += RStep0; RX1 += RStep1
			RowInvZ += ZStepY; RowOffset += TileRowStride
		end
		return
	end

	if SkipZWrite then
		for _ = RowStart, RowEnd do
			const SpanS = math.max(ColMin, math.ceil(if LX0 > LX1 then LX0 else LX1)) :: number
			const SpanE = math.min(ColMax, math.floor(if RX0 < RX1 then RX0 else RX1)) :: number
			if SpanS <= SpanE then
				local CurZ = RowInvZ + SpanS * InvZStepX :: number
				for Off = RowOffset + SpanS * 4, RowOffset + SpanE * 4, 4 do
					if CurZ > buffer.readf32(TileZ, Off) then
						buffer.writeu32(TilePix, Off, PackedColor)
					end
					CurZ += InvZStepX
				end
			end
			LX0 += LStep0; LX1 += LStep1; RX0 += RStep0; RX1 += RStep1
			RowInvZ += ZStepY; RowOffset += TileRowStride
		end
		return
	end

	for _ = RowStart, RowEnd do
		const SpanS = math.max(ColMin, math.ceil(if LX0 > LX1 then LX0 else LX1)) :: number
		const SpanE = math.min(ColMax, math.floor(if RX0 < RX1 then RX0 else RX1)) :: number
		if SpanS <= SpanE then
			local CurZ = RowInvZ + SpanS * InvZStepX :: number
			for Off = RowOffset + SpanS * 4, RowOffset + SpanE * 4, 4 do
				if CurZ > buffer.readf32(TileZ, Off) then
					buffer.writef32(TileZ, Off, CurZ)
					buffer.writeu32(TilePix, Off, PackedColor)
				end
				CurZ += InvZStepX
			end
		end
		LX0 += LStep0; LX1 += LStep1; RX0 += RStep0; RX1 += RStep1
		RowInvZ += ZStepY; RowOffset += TileRowStride
	end
end

local function rasterizeTexturedTileImpl(
	TileW: number, TileH: number,
	FullCover: boolean, SkipZTest: boolean, SkipZWrite: boolean,
	E0: number, E1: number, E2: number,
	E0SX: number, E1SX: number, E2SX: number,
	E0SY: number, E1SY: number, E2SY: number,
	InvZOrigin: number, InvZStepX: number, InvZStepY: number,
	UOrigin: number, UStepX: number, UStepY: number,
	VOrigin: number, VStepX: number, VStepY: number,
	RowMinIn: number?, RowMaxIn: number?, ColMinIn: number?, ColMaxIn: number?,
	PackedColor: number, ActiveTex: buffer,
	TexW: number, TexH: number, TexWMask: number, TexHMask: number,
	TilePix: buffer, TileZ: buffer
)
	const TileRowBytes = TileW * 4 :: number
	const DxMax = TileW - 1 :: number
	const TexRowBytes = TexW * 4 :: number
	const SafeMaxW, SafeMaxH = TexW - 1e-3, TexH - 1e-3
	const AbsZStepFar = math.abs(InvZStepX * SPAN_FAR_CHUNK) :: number

	if FullCover then
		const ShadedTex = TileRasterizerMath.GetShadedTexture(ActiveTex, PackedColor, TexW, TexH)
		if
			rasterizeTexturedFullCoverBilinear(
				TileW, TileH,
				InvZOrigin, InvZStepX, InvZStepY,
				UOrigin, UStepX, UStepY,
				VOrigin, VStepX, VStepY,
				ShadedTex, TexRowBytes, SafeMaxW, SafeMaxH, TexWMask, TexHMask,
				SkipZTest, SkipZWrite, TilePix, TileZ
			)
		then
			return
		end

		local RowInvZ, RowU, RowV = InvZOrigin, UOrigin, VOrigin
		local TileRowOff = 0 :: number
		const EndDelta = DxMax * 4 :: number
		for _ = 0, TileH - 1 do
			drawSpanPreShadedFast(
				TileRowOff, TileRowOff + EndDelta,
				RowInvZ, RowU, RowV,
				InvZStepX, UStepX, VStepX,
				ShadedTex, TexRowBytes, SafeMaxW, SafeMaxH, TexWMask, TexHMask, AbsZStepFar,
				SkipZTest, SkipZWrite, TilePix, TileZ
			)
			RowInvZ += InvZStepY; RowU += UStepY; RowV += VStepY
			TileRowOff += TileRowBytes
		end
		return
	end

	local RowStart = if RowMinIn ~= nil then RowMinIn else 0 :: number
	local RowEnd = if RowMaxIn ~= nil then RowMaxIn else (TileH - 1) :: number
	const ColMin = if ColMinIn ~= nil then ColMinIn else 0 :: number
	const ColMax = if ColMaxIn ~= nil then ColMaxIn else DxMax :: number
	if RowMinIn == nil then
		RowStart, RowEnd = clampHorizontalRowBounds(E0, E1, E2, E0SX, E1SX, E2SX, E0SY, E1SY, E2SY, RowStart, RowEnd)
		if RowStart > RowEnd then return end
	end

	local LX0, LStep0, LX1, LStep1, RX0, RStep0, RX1, RStep1 =
		computePartialEdgeSteppers(E0, E1, E2, E0SX, E1SX, E2SX, E0SY, E1SY, E2SY, RowStart, ColMin, ColMax)
	local TileRowOff = RowStart * TileRowBytes :: number
	local RowInvZ = InvZOrigin + RowStart * InvZStepY :: number
	local RowU = UOrigin + RowStart * UStepY :: number
	local RowV = VOrigin + RowStart * VStepY :: number

	-- Check cache without baking; for tiny partial misses with grayscale shade, shade drawn pixels inline to avoid 4096-texel bake
	const TotalBytes = TexW * TexH * 4 :: number
	const ShadeKey = bit32.band(PackedColor, 0x00FFFFFF) :: number
	const CachedHit = findCachedShadedTexture(ActiveTex, ShadeKey, TotalBytes)
	const EstPixels = (RowEnd - RowStart + 1) * (ColMax - ColMin + 1) :: number
	if CachedHit == nil and EstPixels <= SMALL_INLINE_SHADE_PIXELS then
		const SR = bit32.band(PackedColor, 0xFF) :: number
		const SG = bit32.band(bit32.rshift(PackedColor, 8), 0xFF) :: number
		const SB = bit32.band(bit32.rshift(PackedColor, 16), 0xFF) :: number
		if SR == SG and SG == SB then
			const ShadeMul = if SR > 0 then SR + 1 else 0 :: number
			for _ = RowStart, RowEnd do
				const SpanS = math.max(ColMin, math.ceil(if LX0 > LX1 then LX0 else LX1)) :: number
				const SpanE = math.min(ColMax, math.floor(if RX0 < RX1 then RX0 else RX1)) :: number
				if SpanS <= SpanE then
					drawSpanInlineGrayShade(
						TileRowOff + SpanS * 4, TileRowOff + SpanE * 4,
						RowInvZ + SpanS * InvZStepX, RowU + SpanS * UStepX, RowV + SpanS * VStepX,
						InvZStepX, UStepX, VStepX,
						ActiveTex, ShadeMul, TexRowBytes, TexWMask, TexHMask, AbsZStepFar,
						SkipZTest, SkipZWrite, TilePix, TileZ
					)
				end
				LX0 += LStep0; LX1 += LStep1; RX0 += RStep0; RX1 += RStep1
				RowInvZ += InvZStepY; RowU += UStepY; RowV += VStepY
				TileRowOff += TileRowBytes
			end
			return
		end
	end

	const ShadedTex = CachedHit or TileRasterizerMath.GetShadedTexture(ActiveTex, PackedColor, TexW, TexH)
	for _ = RowStart, RowEnd do
		const SpanS = math.max(ColMin, math.ceil(if LX0 > LX1 then LX0 else LX1)) :: number
		const SpanE = math.min(ColMax, math.floor(if RX0 < RX1 then RX0 else RX1)) :: number
		if SpanS <= SpanE then
			drawSpanPreShadedFast(
				TileRowOff + SpanS * 4, TileRowOff + SpanE * 4,
				RowInvZ + SpanS * InvZStepX, RowU + SpanS * UStepX, RowV + SpanS * VStepX,
				InvZStepX, UStepX, VStepX,
				ShadedTex, TexRowBytes, SafeMaxW, SafeMaxH, TexWMask, TexHMask, AbsZStepFar,
				SkipZTest, SkipZWrite, TilePix, TileZ
			)
		end
		LX0 += LStep0; LX1 += LStep1; RX0 += RStep0; RX1 += RStep1
		RowInvZ += InvZStepY; RowU += UStepY; RowV += VStepY
		TileRowOff += TileRowBytes
	end
end

local function writeSolidTileDirectToBand(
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

local function computeTileZMin(ZBuf: buffer, TileBytes: number): number
	local MinZ = math.huge :: number
	for Off = 0, TileBytes - 4, 4 do
		const ZVal = buffer.readf32(ZBuf, Off) :: number
		if ZVal <= 0 then
			return 0
		end
		if ZVal < MinZ then
			MinZ = ZVal
		end
	end
	return if MinZ < math.huge then MinZ else 0
end

-- Functions --
-- ============================================================================
-- 1. PRE-SHADED L1 TEXTURE CLOCK-LRU CACHE & HOISTED SPAN RASTERIZATION
-- ============================================================================

--[=[
	Returns a pre-shaded RGBA u32 buffer with `PackedColor` lighting and `0xFF000000` alpha baked in.
	@param ActiveTex buffer -- Source unshaded RGBA texel buffer.
	@param PackedColor number -- Packed face lighting color (`0xAABBGGRR`).
	@param TexW number -- Source texture width in texels.
	@param TexH number -- Source texture height in texels.
	@return buffer -- Cached pre-shaded RGBA texel buffer.
]=]
function TileRasterizerMath.GetShadedTexture(
	ActiveTex: buffer,
	PackedColor: number,
	TexW: number,
	TexH: number
): buffer
	const TotalBytes = TexW * TexH * 4 :: number
	const ShadeKey = bit32.band(PackedColor, 0x00FFFFFF) :: number
	const Hit = findCachedShadedTexture(ActiveTex, ShadeKey, TotalBytes)
	if Hit ~= nil then
		return Hit
	end

	-- Second-chance clock eviction keeps hot wall/floor textures resident
	local TargetSlot = ClockHand :: number
	for _ = 1, CACHE_SLOT_COUNT * 2 do
		if CachedRefBits[TargetSlot] == 0 then
			break
		end
		CachedRefBits[TargetSlot] = 0
		TargetSlot = if TargetSlot >= CACHE_SLOT_COUNT then 1 else TargetSlot + 1
	end
	LastHitSlot = TargetSlot
	ClockHand = if TargetSlot >= CACHE_SLOT_COUNT then 1 else TargetSlot + 1

	local OutBuf = CachedShadedBufs[TargetSlot] :: buffer
	if buffer.len(OutBuf) < TotalBytes then
		OutBuf = buffer.create(TotalBytes)
		CachedShadedBufs[TargetSlot] = OutBuf
	end

	CachedSourceBufs[TargetSlot] = ActiveTex
	CachedShadeKeys[TargetSlot] = ShadeKey
	CachedByteLens[TargetSlot] = TotalBytes
	CachedRefBits[TargetSlot] = 1

	local ShadeR = bit32.band(PackedColor, 0xFF) :: number
	local ShadeG = bit32.band(bit32.rshift(PackedColor, 8), 0xFF) :: number
	local ShadeB = bit32.band(bit32.rshift(PackedColor, 16), 0xFF) :: number
	ShadeR = if ShadeR > 0 then ShadeR + 1 else 0
	ShadeG = if ShadeG > 0 then ShadeG + 1 else 0
	ShadeB = if ShadeB > 0 then ShadeB + 1 else 0

	const LastByte = TotalBytes - 4 :: number
	if ShadeR >= 256 and ShadeG >= 256 and ShadeB >= 256 then
		local Off = 0 :: number
		const UnrollLim = LastByte - 12 :: number
		while Off <= UnrollLim do
			buffer.writeu32(OutBuf, Off, bit32.bor(buffer.readu32(ActiveTex, Off), 0xFF000000))
			buffer.writeu32(OutBuf, Off + 4, bit32.bor(buffer.readu32(ActiveTex, Off + 4), 0xFF000000))
			buffer.writeu32(OutBuf, Off + 8, bit32.bor(buffer.readu32(ActiveTex, Off + 8), 0xFF000000))
			buffer.writeu32(OutBuf, Off + 12, bit32.bor(buffer.readu32(ActiveTex, Off + 12), 0xFF000000))
			Off += 16
		end
		while Off <= LastByte do
			buffer.writeu32(OutBuf, Off, bit32.bor(buffer.readu32(ActiveTex, Off), 0xFF000000))
			Off += 4
		end
	elseif ShadeR == ShadeG and ShadeG == ShadeB then
		local Off = 0 :: number
		const UnrollLim = LastByte - 12 :: number
		while Off <= UnrollLim do
			const T0 = buffer.readu32(ActiveTex, Off) :: number
			buffer.writeu32(OutBuf, Off, bit32.bor(
				bit32.band(bit32.rshift(bit32.band(T0, 0x00FF00FF) * ShadeR, 8), 0x00FF00FF),
				bit32.band(bit32.rshift(bit32.band(T0, 0x0000FF00) * ShadeR, 8), 0x0000FF00),
				0xFF000000
			))
			const T1 = buffer.readu32(ActiveTex, Off + 4) :: number
			buffer.writeu32(OutBuf, Off + 4, bit32.bor(
				bit32.band(bit32.rshift(bit32.band(T1, 0x00FF00FF) * ShadeR, 8), 0x00FF00FF),
				bit32.band(bit32.rshift(bit32.band(T1, 0x0000FF00) * ShadeR, 8), 0x0000FF00),
				0xFF000000
			))
			const T2 = buffer.readu32(ActiveTex, Off + 8) :: number
			buffer.writeu32(OutBuf, Off + 8, bit32.bor(
				bit32.band(bit32.rshift(bit32.band(T2, 0x00FF00FF) * ShadeR, 8), 0x00FF00FF),
				bit32.band(bit32.rshift(bit32.band(T2, 0x0000FF00) * ShadeR, 8), 0x0000FF00),
				0xFF000000
			))
			const T3 = buffer.readu32(ActiveTex, Off + 12) :: number
			buffer.writeu32(OutBuf, Off + 12, bit32.bor(
				bit32.band(bit32.rshift(bit32.band(T3, 0x00FF00FF) * ShadeR, 8), 0x00FF00FF),
				bit32.band(bit32.rshift(bit32.band(T3, 0x0000FF00) * ShadeR, 8), 0x0000FF00),
				0xFF000000
			))
			Off += 16
		end
		while Off <= LastByte do
			const TexCol = buffer.readu32(ActiveTex, Off) :: number
			const OutRB = bit32.band(bit32.rshift(bit32.band(TexCol, 0x00FF00FF) * ShadeR, 8), 0x00FF00FF) :: number
			const OutG = bit32.band(bit32.rshift(bit32.band(TexCol, 0x0000FF00) * ShadeR, 8), 0x0000FF00) :: number
			buffer.writeu32(OutBuf, Off, bit32.bor(OutRB, OutG, 0xFF000000))
			Off += 4
		end
	else
		for Off = 0, LastByte, 4 do
			const TexCol = buffer.readu32(ActiveTex, Off) :: number
			const OutR = bit32.rshift(bit32.band(TexCol, 0xFF) * ShadeR, 8) :: number
			const OutG = bit32.rshift(bit32.band(bit32.rshift(TexCol, 8), 0xFF) * ShadeG, 8) :: number
			const OutB = bit32.rshift(bit32.band(bit32.rshift(TexCol, 16), 0xFF) * ShadeB, 8) :: number
			buffer.writeu32(OutBuf, Off, bit32.bor(OutR, bit32.lshift(OutG, 8), bit32.lshift(OutB, 16), 0xFF000000))
		end
	end

	return OutBuf
end

--[=[
	Draws a perspective-correct scanline span from a pre-shaded texture buffer with hoisted
	`SkipZTest`, `SkipZWrite`, reciprocal LUT tail steps, and ULP-safe `InBounds` sub-spans.
	@param Span SpanDrawInput -- Span endpoints, attribute slopes, and target buffers.
]=]
function TileRasterizerMath.DrawPreShadedSpan(Span: SpanDrawInput)
	const TexW, TexH = Span.TexW, Span.TexH
	drawSpanPreShadedFast(
		Span.StartOffset, Span.EndOffset,
		Span.StartInvZ, Span.StartUOverZ, Span.StartVOverZ,
		Span.InvZStepX, Span.UOverZStepX, Span.VOverZStepX,
		Span.ShadedTex, TexW * 4, TexW - 1e-3, TexH - 1e-3,
		Span.TexWMask, Span.TexHMask, math.abs(Span.InvZStepX * SPAN_FAR_CHUNK),
		Span.SkipZTest, Span.SkipZWrite,
		Span.PixelBuf, Span.ZBuf
	)
end

-- ============================================================================
-- 2. UNTEXTURED & TEXTURED L1 TILE RASTERIZERS
-- ============================================================================

--[=[
	Rasterizes an untextured triangle across a single `TileW x TileH` L1 tile buffer.
	@param Tri TileTriInput -- Precomputed tile triangle equations and output buffers.
]=]
function TileRasterizerMath.RasterizeUntexturedTile(Tri: TileTriInput)
	rasterizeUntexturedTileImpl(
		Tri.TileW, Tri.TileH,
		Tri.FullCover, Tri.SkipZTest, Tri.SkipZWrite,
		Tri.E0, Tri.E1, Tri.E2,
		Tri.E0StepX, Tri.E1StepX, Tri.E2StepX,
		Tri.E0StepY, Tri.E1StepY, Tri.E2StepY,
		Tri.InvZOrigin, Tri.InvZStepX, Tri.InvZStepY,
		Tri.RowMin, Tri.RowMax, Tri.ColMin, Tri.ColMax,
		Tri.PackedColor, Tri.TilePixelBuf, Tri.TileZBuf
	)
end

--[=[
	Rasterizes a perspective-correct textured triangle across a single `TileW x TileH` L1 tile buffer.
	@param Tri TileTriInput -- Precomputed tile triangle equations, texture bindings, and target buffers.
]=]
function TileRasterizerMath.RasterizeTexturedTile(Tri: TileTriInput)
	const TexW = Tri.TexWidth :: number
	const TexWMask = Tri.TexWMask :: number
	const TexHMask = Tri.TexHMask :: number
	const TexH = TexHMask + 1 :: number
	const SU0, SV0 = Tri.SU0 :: number, Tri.SV0 :: number
	const SU1, SV1 = Tri.SU1 :: number, Tri.SV1 :: number
	const SU2, SV2 = Tri.SU2 :: number, Tri.SV2 :: number
	const E0SX, E1SX, E2SX = Tri.E0StepX, Tri.E1StepX, Tri.E2StepX
	const E0SY, E1SY, E2SY = Tri.E0StepY, Tri.E1StepY, Tri.E2StepY
	const E0, E1, E2 = Tri.E0, Tri.E1, Tri.E2

	rasterizeTexturedTileImpl(
		Tri.TileW, Tri.TileH,
		Tri.FullCover, Tri.SkipZTest, Tri.SkipZWrite,
		E0, E1, E2, E0SX, E1SX, E2SX, E0SY, E1SY, E2SY,
		Tri.InvZOrigin, Tri.InvZStepX, Tri.InvZStepY,
		E0 * SU0 + E1 * SU1 + E2 * SU2,
		E0SX * SU0 + E1SX * SU1 + E2SX * SU2,
		E0SY * SU0 + E1SY * SU1 + E2SY * SU2,
		E0 * SV0 + E1 * SV1 + E2 * SV2,
		E0SX * SV0 + E1SX * SV1 + E2SX * SV2,
		E0SY * SV0 + E1SY * SV1 + E2SY * SV2,
		Tri.RowMin, Tri.RowMax, Tri.ColMin, Tri.ColMax,
		Tri.PackedColor, Tri.ActiveTex :: buffer,
		TexW, TexH, TexWMask, TexHMask,
		Tri.TilePixelBuf, Tri.TileZBuf
	)
end

-- ============================================================================
-- 3. CONSERVATIVE + LAZY HI-Z DUAL-STREAM TILE BAND RASTERIZATION
-- ============================================================================

--[=[
	Rasterizes dual 32-byte untextured and 64-byte textured triangle streams for a worker's band
	directly into `Input.BandPixelBuf`.
	@param Input BandRenderInput -- Dual triangle streams, texture table, and target screen band.
]=]
function TileRasterizerMath.RasterizeBandDual(Input: BandRenderInput)
	const BandStartY, BandEndY = Input.BandStartY, Input.BandEndY
	const ActiveWidth, ActiveHeight = Input.ActiveWidth, Input.ActiveHeight
	if BandStartY > BandEndY or ActiveWidth <= 0 or ActiveHeight <= 0 then
		return
	end

	const BandPixelBuf = Input.BandPixelBuf
	const BandHeight = BandEndY - BandStartY + 1 :: number
	const BandRowStride = ActiveWidth * 4 :: number
	const BandByteLength = BandHeight * BandRowStride :: number

	if Input.UntexBytes <= 0 and Input.TexBytes <= 0 then
		buffer.copy(BandPixelBuf, 0, BufferHelper.EnsureClearTemplate(BandByteLength), 0, BandByteLength)
		return
	end

	const TilesX = math.ceil(ActiveWidth / TILE_SIZE) :: number
	const BandTilesY = math.ceil(BandHeight / TILE_SIZE) :: number
	const TotalBandTiles = TilesX * BandTilesY :: number
	const TexW, TexH = Input.TextureWidth, Input.TextureHeight
	const TexWMask, TexHMask = TexW - 1, TexH - 1

	buffer.fill(TileHead, 0, 0xFF, TotalBandTiles * 4)

	-- Reverse head-prepend: Textured first, then Untextured -> TileHead reads Untextured front-to-back, then Textured front-to-back
	local BinCursor = 0 :: number
	if Input.TexBytes > 0 then
		BinCursor = binTexturedReverse(Input.TexBuf, Input.TexBytes, TexW, TexH, TilesX, BandTilesY, BandStartY, BandEndY, ActiveWidth, BinCursor)
	end
	if Input.UntexBytes > 0 then
		BinCursor = binUntexturedReverse(Input.UntexBuf, Input.UntexBytes, TilesX, BandTilesY, BandStartY, BandEndY, ActiveWidth, BinCursor)
	end
	if BinCursor <= 0 then
		buffer.copy(BandPixelBuf, 0, BufferHelper.EnsureClearTemplate(BandByteLength), 0, BandByteLength)
		return
	end

	const UntexBuf, TexBuf = Input.UntexBuf, Input.TexBuf
	const TextureBuffers = Input.TextureBuffers
	const ClearStripTemplate = BufferHelper.EnsureClearTemplate(TILE_SIZE * BandRowStride)

	for Ty = 0, BandTilesY - 1 do
		const TileY0 = BandStartY + Ty * TILE_SIZE :: number
		const TileH = math.min(TILE_SIZE, BandEndY - TileY0 + 1) :: number
		const DyMax = TileH - 1 :: number
		const TileY1 = TileY0 + DyMax :: number
		const RowTileBase = Ty * TilesX :: number
		const BandStripOff = (TileY0 - BandStartY) * BandRowStride :: number

		local RowAnyEntry = false :: boolean
		for Tx = 0, TilesX - 1 do
			if buffer.readi32(TileHead, (RowTileBase + Tx) * 4) >= 0 then
				RowAnyEntry = true
				break
			end
		end
		if not RowAnyEntry then
			buffer.copy(BandPixelBuf, BandStripOff, ClearStripTemplate, 0, TileH * BandRowStride)
			continue
		end

		local Tx = 0 :: number
		while Tx < TilesX do
			const FirstEntry = buffer.readi32(TileHead, (RowTileBase + Tx) * 4) :: number
			if FirstEntry < 0 then
				-- Coalesce consecutive empty tiles into one wider row-copy loop
				const RunStartX = Tx * TILE_SIZE :: number
				local RunEndTx = Tx + 1 :: number
				while RunEndTx < TilesX and buffer.readi32(TileHead, (RowTileBase + RunEndTx) * 4) < 0 do
					RunEndTx += 1
				end
				const RunPixelW = math.min(ActiveWidth, RunEndTx * TILE_SIZE) - RunStartX :: number
				const RunRowBytes = RunPixelW * 4 :: number
				local DstOff = BandStripOff + RunStartX * 4 :: number
				for _ = 0, TileH - 1 do
					buffer.copy(BandPixelBuf, DstOff, ClearStripTemplate, 0, RunRowBytes)
					DstOff += BandRowStride
				end
				Tx = RunEndTx
				continue
			end

			const TileX0 = Tx * TILE_SIZE :: number
			const TileW = math.min(TILE_SIZE, ActiveWidth - TileX0) :: number
			const TileRowBytes = TileW * 4 :: number
			const DxMax = TileW - 1 :: number
			const TileX1 = TileX0 + DxMax :: number
			const TileBytes = TileRowBytes * TileH :: number
			local HasDrawnInTile = false :: boolean
			local DirectWritten = false :: boolean
			local DrawnCount = 0 :: number
			local TileMinZ, TileMaxZ = 0, 0
			local EntryIdx = FirstEntry :: number

			while EntryIdx >= 0 do
				const EntryOff = EntryIdx * 8 :: number
				const PackedRef = buffer.readu32(BinEntries, EntryOff) :: number
				EntryIdx = buffer.readi32(BinEntries, EntryOff + 4)

				const IsTex = bit32.btest(PackedRef, TEXTURED_FLAG_BIT)
				const HasSetup = bit32.btest(PackedRef, SETUP_FLAG_BIT)
				const PayloadOff = bit32.band(PackedRef, OFFSET_VALUE_MASK) :: number

				local E0SX: number, E1SX: number, E2SX: number
				local E0SY: number, E1SY: number, E2SY: number
				local E0: number, E1: number, E2: number
				local InvZOrigin: number, InvZStepX: number, InvZStepY: number
				local TriMinX: number, TriMaxX: number, TriMinY: number, TriMaxY: number
				local PackedColor: number
				local ActiveTex: buffer? = nil
				local UOrigin, UStepX, UStepY = 0, 0, 0
				local VOrigin, VStepX, VStepY = 0, 0, 0

				if HasSetup then
					const SBuf = if IsTex then SetupTexBuf else SetupUntexBuf
					E0SX, E1SX, E2SX = buffer.readi32(SBuf, PayloadOff), buffer.readi32(SBuf, PayloadOff + 4), buffer.readi32(SBuf, PayloadOff + 8)
					E0SY, E1SY, E2SY = buffer.readi32(SBuf, PayloadOff + 12), buffer.readi32(SBuf, PayloadOff + 16), buffer.readi32(SBuf, PayloadOff + 20)
					E0 = TileX0 * E0SX + TileY0 * E0SY + buffer.readi32(SBuf, PayloadOff + 24)
					E1 = TileX0 * E1SX + TileY0 * E1SY + buffer.readi32(SBuf, PayloadOff + 28)
					E2 = TileX0 * E2SX + TileY0 * E2SY + buffer.readi32(SBuf, PayloadOff + 32)
					const MaxE0 = E0 + (if E0SX > 0 then DxMax * E0SX else 0) + (if E0SY > 0 then DyMax * E0SY else 0) :: number
					const MaxE1 = E1 + (if E1SX > 0 then DxMax * E1SX else 0) + (if E1SY > 0 then DyMax * E1SY else 0) :: number
					const MaxE2 = E2 + (if E2SX > 0 then DxMax * E2SX else 0) + (if E2SY > 0 then DyMax * E2SY else 0) :: number
					if MaxE0 < 0 or MaxE1 < 0 or MaxE2 < 0 then continue end

					const Dx0 = TileX0 - buffer.readi16(SBuf, PayloadOff + 36) :: number
					const Dy0 = TileY0 - buffer.readi16(SBuf, PayloadOff + 38) :: number
					InvZStepX, InvZStepY = buffer.readf64(SBuf, PayloadOff + 64), buffer.readf64(SBuf, PayloadOff + 72)
					InvZOrigin = buffer.readf64(SBuf, PayloadOff + 56) + Dx0 * InvZStepX + Dy0 * InvZStepY
					const TriTileMaxZ = InvZOrigin
						+ (if InvZStepX > 0 then DxMax * InvZStepX else 0)
						+ (if InvZStepY > 0 then DyMax * InvZStepY else 0) :: number
					if TriTileMaxZ <= TileMinZ then continue end

					TriMinX, TriMaxX = buffer.readi16(SBuf, PayloadOff + 40), buffer.readi16(SBuf, PayloadOff + 42)
					TriMinY, TriMaxY = buffer.readi16(SBuf, PayloadOff + 44), buffer.readi16(SBuf, PayloadOff + 46)
					PackedColor = buffer.readu32(SBuf, PayloadOff + 48)
					if IsTex then
						ActiveTex = TextureBuffers[buffer.readu32(SBuf, PayloadOff + 52)]
						if ActiveTex ~= nil then
							UStepX, UStepY = buffer.readf64(SBuf, PayloadOff + 88), buffer.readf64(SBuf, PayloadOff + 96)
							UOrigin = buffer.readf64(SBuf, PayloadOff + 80) + Dx0 * UStepX + Dy0 * UStepY
							VStepX, VStepY = buffer.readf64(SBuf, PayloadOff + 112), buffer.readf64(SBuf, PayloadOff + 120)
							VOrigin = buffer.readf64(SBuf, PayloadOff + 104) + Dx0 * VStepX + Dy0 * VStepY
						end
					end
				else
					const SrcBuf = if IsTex then TexBuf else UntexBuf
					const V1Off = if IsTex then PayloadOff + 16 else PayloadOff + 8 :: number
					const V2Off = if IsTex then PayloadOff + 32 else PayloadOff + 16 :: number
					const V0X, V0Y, SInvZ0 = buffer.readi16(SrcBuf, PayloadOff), buffer.readi16(SrcBuf, PayloadOff + 2), buffer.readf32(SrcBuf, PayloadOff + 4)
					const V1X, V1Y, SInvZ1 = buffer.readi16(SrcBuf, V1Off), buffer.readi16(SrcBuf, V1Off + 2), buffer.readf32(SrcBuf, V1Off + 4)
					const V2X, V2Y, SInvZ2 = buffer.readi16(SrcBuf, V2Off), buffer.readi16(SrcBuf, V2Off + 2), buffer.readf32(SrcBuf, V2Off + 4)
					E0SX, E1SX, E2SX = V2Y - V1Y, V0Y - V2Y, V1Y - V0Y
					E0SY, E1SY, E2SY = V1X - V2X, V2X - V0X, V0X - V1X
					E0 = (TileX0 - V1X) * E0SX + (TileY0 - V1Y) * E0SY
					E1 = (TileX0 - V2X) * E1SX + (TileY0 - V2Y) * E1SY
					E2 = (TileX0 - V0X) * E2SX + (TileY0 - V0Y) * E2SY
					const MaxE0 = E0 + (if E0SX > 0 then DxMax * E0SX else 0) + (if E0SY > 0 then DyMax * E0SY else 0) :: number
					const MaxE1 = E1 + (if E1SX > 0 then DxMax * E1SX else 0) + (if E1SY > 0 then DyMax * E1SY else 0) :: number
					const MaxE2 = E2 + (if E2SX > 0 then DxMax * E2SX else 0) + (if E2SY > 0 then DyMax * E2SY else 0) :: number
					if MaxE0 < 0 or MaxE1 < 0 or MaxE2 < 0 then continue end

					InvZOrigin = E0 * SInvZ0 + E1 * SInvZ1 + E2 * SInvZ2
					InvZStepX = E0SX * SInvZ0 + E1SX * SInvZ1 + E2SX * SInvZ2
					InvZStepY = E0SY * SInvZ0 + E1SY * SInvZ1 + E2SY * SInvZ2
					const TriTileMaxZ = InvZOrigin
						+ (if InvZStepX > 0 then DxMax * InvZStepX else 0)
						+ (if InvZStepY > 0 then DyMax * InvZStepY else 0) :: number
					if TriTileMaxZ <= TileMinZ then continue end

					TriMinX, TriMaxX = math.min(V0X, V1X, V2X), math.max(V0X, V1X, V2X)
					TriMinY, TriMaxY = math.min(V0Y, V1Y, V2Y), math.max(V0Y, V1Y, V2Y)
					if IsTex then
						PackedColor = buffer.readu32(TexBuf, PayloadOff + 48)
						ActiveTex = TextureBuffers[buffer.readu32(TexBuf, PayloadOff + 52)]
						if ActiveTex ~= nil then
							const SU0, SV0 = buffer.readf32(TexBuf, PayloadOff + 8) * TexW, buffer.readf32(TexBuf, PayloadOff + 12) * TexH
							const SU1, SV1 = buffer.readf32(TexBuf, PayloadOff + 24) * TexW, buffer.readf32(TexBuf, PayloadOff + 28) * TexH
							const SU2, SV2 = buffer.readf32(TexBuf, PayloadOff + 40) * TexW, buffer.readf32(TexBuf, PayloadOff + 44) * TexH
							UOrigin = E0 * SU0 + E1 * SU1 + E2 * SU2
							UStepX = E0SX * SU0 + E1SX * SU1 + E2SX * SU2
							UStepY = E0SY * SU0 + E1SY * SU1 + E2SY * SU2
							VOrigin = E0 * SV0 + E1 * SV1 + E2 * SV2
							VStepX = E0SX * SV0 + E1SX * SV1 + E2SX * SV2
							VStepY = E0SY * SV0 + E1SY * SV1 + E2SY * SV2
						end
					else
						PackedColor = buffer.readu32(UntexBuf, PayloadOff + 24)
					end
				end

				local FullCover = false :: boolean
				if TriMinX <= TileX0 and TriMaxX >= TileX1 and TriMinY <= TileY0 and TriMaxY >= TileY1 then
					const MinE0 = E0 + (if E0SX < 0 then DxMax * E0SX else 0) + (if E0SY < 0 then DyMax * E0SY else 0) :: number
					const MinE1 = E1 + (if E1SX < 0 then DxMax * E1SX else 0) + (if E1SY < 0 then DyMax * E1SY else 0) :: number
					const MinE2 = E2 + (if E2SX < 0 then DxMax * E2SX else 0) + (if E2SY < 0 then DyMax * E2SY else 0) :: number
					FullCover = (MinE0 >= 0 and MinE1 >= 0 and MinE2 >= 0)
				end

				const HasMoreEntries = (EntryIdx >= 0) :: boolean
				-- Single-triangle solid FullCover tile writes straight into BandPixelBuf (skips TilePixelBuf + 16 copies)
				if not HasDrawnInTile and FullCover and not HasMoreEntries and ActiveTex == nil then
					writeSolidTileDirectToBand(BandPixelBuf, BandStripOff + TileX0 * 4, BandRowStride, TileW, TileH, PackedColor)
					DirectWritten = true
					break
				end

				const TriTileMaxZ = InvZOrigin
					+ (if InvZStepX > 0 then DxMax * InvZStepX else 0)
					+ (if InvZStepY > 0 then DyMax * InvZStepY else 0) :: number
				const TriTileMinZ = if HasDrawnInTile or FullCover
					then (InvZOrigin + (if InvZStepX < 0 then DxMax * InvZStepX else 0) + (if InvZStepY < 0 then DyMax * InvZStepY else 0))
					else 0 :: number
				const SkipZTest = if not HasDrawnInTile then true else (TriTileMinZ > TileMaxZ)
				if not HasDrawnInTile then
					if not FullCover then
						buffer.copy(TilePixelBuf, 0, TileClearTemplate, 0, TileBytes)
					end
					if HasMoreEntries and not FullCover then
						buffer.fill(TileZBuf, 0, 0, TileBytes)
					end
					HasDrawnInTile = true
				end

				const RowMin = math.max(0, TriMinY - TileY0) :: number
				const RowMax = math.min(DyMax, TriMaxY - TileY0) :: number
				const ColMin = math.max(0, TriMinX - TileX0) :: number
				const ColMax = math.min(DxMax, TriMaxX - TileX0) :: number

				if ActiveTex ~= nil then
					rasterizeTexturedTileImpl(
						TileW, TileH, FullCover, SkipZTest, not HasMoreEntries,
						E0, E1, E2, E0SX, E1SX, E2SX, E0SY, E1SY, E2SY,
						InvZOrigin, InvZStepX, InvZStepY,
						UOrigin, UStepX, UStepY, VOrigin, VStepX, VStepY,
						RowMin, RowMax, ColMin, ColMax,
						PackedColor, ActiveTex, TexW, TexH, TexWMask, TexHMask,
						TilePixelBuf, TileZBuf
					)
				else
					rasterizeUntexturedTileImpl(
						TileW, TileH, FullCover, SkipZTest, not HasMoreEntries,
						E0, E1, E2, E0SX, E1SX, E2SX, E0SY, E1SY, E2SY,
						InvZOrigin, InvZStepX, InvZStepY,
						RowMin, RowMax, ColMin, ColMax,
						PackedColor, TilePixelBuf, TileZBuf
					)
				end

				DrawnCount += 1
				if TriTileMaxZ > TileMaxZ then TileMaxZ = TriTileMaxZ end
				if FullCover and TriTileMinZ > TileMinZ then
					TileMinZ = TriTileMinZ
				elseif TileMinZ == 0 and HasMoreEntries and (DrawnCount == 2 or DrawnCount == 4) then
					const ScannedMin = computeTileZMin(TileZBuf, TileBytes)
					if ScannedMin > 0 then TileMinZ = ScannedMin end
				end
			end

			if not DirectWritten then
				local DstOff = BandStripOff + TileX0 * 4 :: number
				if HasDrawnInTile then
					local SrcOff = 0 :: number
					for _ = 0, TileH - 1 do
						buffer.copy(BandPixelBuf, DstOff, TilePixelBuf, SrcOff, TileRowBytes)
						SrcOff += TileRowBytes
						DstOff += BandRowStride
					end
				else
					for _ = 0, TileH - 1 do
						buffer.copy(BandPixelBuf, DstOff, TileClearTemplate, 0, TileRowBytes)
						DstOff += BandRowStride
					end
				end
			end

			Tx += 1
		end
	end
end

return TileRasterizerMath
