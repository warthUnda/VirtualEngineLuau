--!strict
--!native
--!optimize 2

--[=[
	@class TileRasterizerMath
	Software rasterizer core. Bins triangles into 32x32 tiles, rasterizes each tile in a small
	L1-sized scratch buffer, and copies the result into the worker's band.

	Also holds a small ring cache of pre-lit textures and the span drawer used for textured tris.
	Anything with more than a couple of inputs takes a reusable struct so call sites stay short.
]=]

-- Libraries --
-- Climbing up from `script` on purpose: Luau LSP can't follow a GetService local through
-- WaitForChild chains ("unsupported path"), but it handles script.Parent just fine.
-- Core -> Render -> Systems -> Shared, then down into Configs.
const RenderConfig = require(script.Parent.Parent.Parent.Parent:WaitForChild("Configs"):WaitForChild("RenderConfig"))
const BufferHelper = require(script.Parent:WaitForChild("BufferHelper"))

-- Configs --
const TILE_SIZE = (RenderConfig.RasterTileSize or 32) :: number
const TILE_MAX_DELTA = TILE_SIZE - 1
const UNTEXTURED_STRIDE = (RenderConfig.UntexturedBufferLayoutSize or 32) :: number
const TEXTURED_STRIDE = (RenderConfig.RenderBufferLayoutSize or 64) :: number
const MAX_WIDTH = RenderConfig.RenderWidth :: number
const MAX_HEIGHT = RenderConfig.RenderHeight :: number
const MAX_TILES = math.ceil(MAX_WIDTH / TILE_SIZE) * math.ceil(MAX_HEIGHT / TILE_SIZE)
const MAX_BIN_ENTRIES = (RenderConfig.MaxTileBinEntries or 262144) :: number

-- Top bit of a bin entry says "this triangle came from the textured stream",
-- the lower 31 bits are the byte offset into that stream.
const TEXTURED_FLAG_BIT = 0x80000000
const OFFSET_VALUE_MASK = 0x7FFFFFFF

const CACHE_SLOT_COUNT = (RenderConfig.ShadedTextureCacheSlots or 16) :: number
const DEFAULT_TEX_SIZE = (RenderConfig.TextureSize or 64) :: number
const MAX_TEX_SLOT_BYTES = (RenderConfig.ShadedTextureSlotBytes or (DEFAULT_TEX_SIZE * DEFAULT_TEX_SIZE * 4)) :: number
const SPAN_FAR_CHUNK = (RenderConfig.SpanFarSubdivisionPixels or 16) :: number
const SPAN_NEAR_CHUNK = (RenderConfig.SpanNearSubdivisionPixels or 8) :: number
const SPAN_SLOPE_THRESHOLD = (RenderConfig.SpanPerspectiveSlopeThreshold or 0.15) :: number
const INV_SPAN_FAR_CHUNK = 1 / SPAN_FAR_CHUNK
const INV_SPAN_NEAR_CHUNK = 1 / SPAN_NEAR_CHUNK
const MAX_SPAN_CHUNK = math.max(SPAN_FAR_CHUNK, SPAN_NEAR_CHUNK)

-- alpha 0 so the sky shows through anywhere no triangle lands. has to match BufferHelper.
-- (the old ClearColorR/G/B config values aren't used anymore)
const PACKED_CLEAR_COLOR = 0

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
	BandZBuf: buffer?,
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
local NextEvictSlot = 1
local LastHitSlot = 1

-- Buffers --
const TilePixelBuf = buffer.create(TILE_SIZE * TILE_SIZE * 4)
const TileZBuf = buffer.create(TILE_SIZE * TILE_SIZE * 4)
const TileClearTemplate = buffer.create(TILE_SIZE * TILE_SIZE * 4)
const TileHead = buffer.create(MAX_TILES * 4)
const TileTail = buffer.create(MAX_TILES * 4)
const BinTriRef = buffer.create(MAX_BIN_ENTRIES * 4)
const BinNext = buffer.create(MAX_BIN_ENTRIES * 4)
const InvStepsBuf = buffer.create((MAX_SPAN_CHUNK + 1) * 8)

for ClearIdx = 0, TILE_SIZE * TILE_SIZE * 4 - 4, 4 do
	buffer.writeu32(TileClearTemplate, ClearIdx, PACKED_CLEAR_COLOR)
end

-- lookup table of 1/n so the span tail doesn't need a divide
for StepCount = 1, MAX_SPAN_CHUNK do
	buffer.writef64(InvStepsBuf, StepCount * 8, 1 / StepCount)
end

-- Tables --
const CachedSourceBufs = table.create(CACHE_SLOT_COUNT) :: { buffer? }
const CachedShadeKeys = table.create(CACHE_SLOT_COUNT, -1) :: { number }
const CachedByteLens = table.create(CACHE_SLOT_COUNT, 0) :: { number }
const CachedShadedBufs = table.create(CACHE_SLOT_COUNT) :: { buffer }
for SlotIdx = 1, CACHE_SLOT_COUNT do
	CachedShadedBufs[SlotIdx] = buffer.create(MAX_TEX_SLOT_BYTES)
end

-- These two get reused for every span / tile so we never allocate in the hot path.
const SharedSpanCtx: SpanDrawInput = {
	StartOffset = 0,
	EndOffset = 0,
	StartInvZ = 0,
	StartUOverZ = 0,
	StartVOverZ = 0,
	InvZStepX = 0,
	UOverZStepX = 0,
	VOverZStepX = 0,
	ShadedTex = TileClearTemplate,
	TexW = 1,
	TexH = 1,
	TexWMask = 0,
	TexHMask = 0,
	SkipZTest = false,
	SkipZWrite = false,
	PixelBuf = TilePixelBuf,
	ZBuf = TileZBuf,
}

const SharedTriCtx: TileTriInput = {
	TileW = TILE_SIZE,
	TileH = TILE_SIZE,
	FullCover = false,
	SkipZTest = false,
	SkipZWrite = false,
	E0 = 0,
	E1 = 0,
	E2 = 0,
	E0StepX = 0,
	E1StepX = 0,
	E2StepX = 0,
	E0StepY = 0,
	E1StepY = 0,
	E2StepY = 0,
	SInvZ0 = 0,
	SInvZ1 = 0,
	SInvZ2 = 0,
	InvZOrigin = 0,
	InvZStepX = 0,
	InvZStepY = 0,
	RowMin = 0,
	RowMax = 0,
	ColMin = 0,
	ColMax = 0,
	PackedColor = 0,
	TilePixelBuf = TilePixelBuf,
	TileZBuf = TileZBuf,
}

local TileRasterizerMath = {
	TileSize = TILE_SIZE,
	UntexturedStride = UNTEXTURED_STRIDE,
	TexturedStride = TEXTURED_STRIDE,
}

-- Local Functions --

-- Works out where each edge crosses a row, so we can get the left/right span bounds
-- without testing every pixel. Returns (LX0, LStep0, LX1, LStep1, RX0, RStep0, RX1, RStep1).
local function computePartialEdgeSteppers(
	Tri: TileTriInput,
	RowStart: number,
	ColMin: number,
	ColMax: number
): (number, number, number, number, number, number, number, number)
	local LX0, LStep0, LX1, LStep1 = ColMin, 0, ColMin, 0
	local RX0, RStep0, RX1, RStep1 = ColMax, 0, ColMax, 0
	local HasL0, HasR0 = false, false

	const E0SX, E1SX, E2SX = Tri.E0StepX, Tri.E1StepX, Tri.E2StepX
	const E0SY, E1SY, E2SY = Tri.E0StepY, Tri.E1StepY, Tri.E2StepY

	if E0SX > 0 then
		const Inv = 1 / E0SX
		LX0, LStep0, HasL0 = -(Tri.E0 + RowStart * E0SY) * Inv - 1e-9, -E0SY * Inv, true
	elseif E0SX < 0 then
		const Inv = 1 / E0SX
		RX0, RStep0, HasR0 = -(Tri.E0 + RowStart * E0SY) * Inv + 1e-9, -E0SY * Inv, true
	end

	if E1SX > 0 then
		const Inv = 1 / E1SX
		const XV, XS = -(Tri.E1 + RowStart * E1SY) * Inv - 1e-9, -E1SY * Inv
		if not HasL0 then LX0, LStep0, HasL0 = XV, XS, true else LX1, LStep1 = XV, XS end
	elseif E1SX < 0 then
		const Inv = 1 / E1SX
		const XV, XS = -(Tri.E1 + RowStart * E1SY) * Inv + 1e-9, -E1SY * Inv
		if not HasR0 then RX0, RStep0, HasR0 = XV, XS, true else RX1, RStep1 = XV, XS end
	end

	if E2SX > 0 then
		const Inv = 1 / E2SX
		const XV, XS = -(Tri.E2 + RowStart * E2SY) * Inv - 1e-9, -E2SY * Inv
		if not HasL0 then LX0, LStep0 = XV, XS else LX1, LStep1 = XV, XS end
	elseif E2SX < 0 then
		const Inv = 1 / E2SX
		const XV, XS = -(Tri.E2 + RowStart * E2SY) * Inv + 1e-9, -E2SY * Inv
		if not HasR0 then RX0, RStep0 = XV, XS else RX1, RStep1 = XV, XS end
	end

	return LX0, LStep0, LX1, LStep1, RX0, RStep0, RX1, RStep1
end

-- Edges with no X step (perfectly horizontal) can't be solved for X, so they
-- just trim the row range instead. Returns (1, 0) when nothing is left to draw.
local function clampHorizontalRowBounds(Tri: TileTriInput, RowStartIn: number, RowEndIn: number): (number, number)
	local RowStart, RowEnd = RowStartIn, RowEndIn
	if Tri.E0StepX == 0 then
		const EVal = Tri.E0 + RowStart * Tri.E0StepY
		if EVal < 0 and Tri.E0StepY <= 0 then
			return 1, 0
		elseif EVal < 0 and Tri.E0StepY > 0 then
			RowStart += (-EVal + Tri.E0StepY - 1) // Tri.E0StepY
		elseif Tri.E0StepY < 0 then
			const Lim = RowStart + EVal // -Tri.E0StepY
			if Lim < RowEnd then RowEnd = Lim end
		end
	end
	if Tri.E1StepX == 0 then
		const EVal = Tri.E1 + RowStart * Tri.E1StepY
		if EVal < 0 and Tri.E1StepY <= 0 then
			return 1, 0
		elseif EVal < 0 and Tri.E1StepY > 0 then
			RowStart += (-EVal + Tri.E1StepY - 1) // Tri.E1StepY
		elseif Tri.E1StepY < 0 then
			const Lim = RowStart + EVal // -Tri.E1StepY
			if Lim < RowEnd then RowEnd = Lim end
		end
	end
	if Tri.E2StepX == 0 then
		const EVal = Tri.E2 + RowStart * Tri.E2StepY
		if EVal < 0 and Tri.E2StepY <= 0 then
			return 1, 0
		elseif EVal < 0 and Tri.E2StepY > 0 then
			RowStart += (-EVal + Tri.E2StepY - 1) // Tri.E2StepY
		elseif Tri.E2StepY < 0 then
			const Lim = RowStart + EVal // -Tri.E2StepY
			if Lim < RowEnd then RowEnd = Lim end
		end
	end
	return RowStart, RowEnd
end

-- Walks one triangle stream and drops every triangle into the linked list of each tile it touches.
-- Returns the next free bin slot (or MAX_BIN_ENTRIES if we ran out of room).
local function binTriangleStream(
	StreamBuf: buffer,
	ByteCount: number,
	IsTextured: boolean,
	TilesX: number,
	BandTilesY: number,
	BandStartY: number,
	BandEndY: number,
	ActiveWidth: number,
	BinCursor: number
): number
	const Stride = if IsTextured then TEXTURED_STRIDE else UNTEXTURED_STRIDE
	const FlagBit = if IsTextured then TEXTURED_FLAG_BIT else 0
	const V1Delta = if IsTextured then 16 else 8
	const V2Delta = if IsTextured then 32 else 16
	const MaxXLimit = ActiveWidth - 1
	local NextBin = BinCursor
	local ReadOff = 0

	while ReadOff < ByteCount do
		const V0X, V0Y = buffer.readi16(StreamBuf, ReadOff), buffer.readi16(StreamBuf, ReadOff + 2)
		const V1Off, V2Off = ReadOff + V1Delta, ReadOff + V2Delta
		const V1X, V1Y = buffer.readi16(StreamBuf, V1Off), buffer.readi16(StreamBuf, V1Off + 2)
		const V2X, V2Y = buffer.readi16(StreamBuf, V2Off), buffer.readi16(StreamBuf, V2Off + 2)

		const MinX = math.max(0, math.min(V0X, V1X, V2X))
		const MaxX = math.min(MaxXLimit, math.max(V0X, V1X, V2X))
		const MinY = math.max(BandStartY, math.min(V0Y, V1Y, V2Y))
		const MaxY = math.min(BandEndY, math.max(V0Y, V1Y, V2Y))

		if MinX <= MaxX and MinY <= MaxY then
			const TxMin, TxMax = MinX // TILE_SIZE, MaxX // TILE_SIZE
			const TyMin = (MinY - BandStartY) // TILE_SIZE
			const TyMax = math.min(BandTilesY - 1, (MaxY - BandStartY) // TILE_SIZE)
			const PackedRef = bit32.bor(FlagBit, ReadOff)

			if TxMax > TxMin and TyMax > TyMin then
				-- big triangle: test each tile's corner against the edges so we skip tiles it doesn't touch
				const E0StepX, E1StepX, E2StepX = V2Y - V1Y, V0Y - V2Y, V1Y - V0Y
				const E0StepY, E1StepY, E2StepY = V1X - V2X, V2X - V0X, V0X - V1X
				const StartTileX = TxMin * TILE_SIZE
				const StartTileY = BandStartY + TyMin * TILE_SIZE
				const C0 = (if E0StepX > 0 then TILE_MAX_DELTA * E0StepX else 0) + (if E0StepY > 0 then TILE_MAX_DELTA * E0StepY else 0)
				const C1 = (if E1StepX > 0 then TILE_MAX_DELTA * E1StepX else 0) + (if E1StepY > 0 then TILE_MAX_DELTA * E1StepY else 0)
				const C2 = (if E2StepX > 0 then TILE_MAX_DELTA * E2StepX else 0) + (if E2StepY > 0 then TILE_MAX_DELTA * E2StepY else 0)
				const TileStepX0, TileStepX1, TileStepX2 = E0StepX * TILE_SIZE, E1StepX * TILE_SIZE, E2StepX * TILE_SIZE
				const TileStepY0, TileStepY1, TileStepY2 = E0StepY * TILE_SIZE, E1StepY * TILE_SIZE, E2StepY * TILE_SIZE
				local RowE0 = (StartTileX - V1X) * E0StepX + (StartTileY - V1Y) * E0StepY + C0
				local RowE1 = (StartTileX - V2X) * E1StepX + (StartTileY - V2Y) * E1StepY + C1
				local RowE2 = (StartTileX - V0X) * E2StepX + (StartTileY - V0Y) * E2StepY + C2

				for Ty = TyMin, TyMax do
					const RowTileBase = Ty * TilesX
					local CurE0, CurE1, CurE2 = RowE0, RowE1, RowE2
					for Tx = TxMin, TxMax do
						if CurE0 >= 0 and CurE1 >= 0 and CurE2 >= 0 then
							if NextBin >= MAX_BIN_ENTRIES then
								return NextBin
							end
							const TileOff = (RowTileBase + Tx) * 4
							const EntryOff = NextBin * 4
							buffer.writeu32(BinTriRef, EntryOff, PackedRef)
							buffer.writei32(BinNext, EntryOff, -1)
							const PrevTail = buffer.readi32(TileTail, TileOff)
							if PrevTail < 0 then
								buffer.writei32(TileHead, TileOff, NextBin)
							else
								buffer.writei32(BinNext, PrevTail * 4, NextBin)
							end
							buffer.writei32(TileTail, TileOff, NextBin)
							NextBin += 1
						end
						CurE0 += TileStepX0; CurE1 += TileStepX1; CurE2 += TileStepX2
					end
					RowE0 += TileStepY0; RowE1 += TileStepY1; RowE2 += TileStepY2
				end
			else
				-- small triangle (one tile wide or tall): just add it to every tile in its bounds
				for Ty = TyMin, TyMax do
					const RowTileBase = Ty * TilesX
					for Tx = TxMin, TxMax do
						if NextBin >= MAX_BIN_ENTRIES then
							return NextBin
						end
						const TileOff = (RowTileBase + Tx) * 4
						const EntryOff = NextBin * 4
						buffer.writeu32(BinTriRef, EntryOff, PackedRef)
						buffer.writei32(BinNext, EntryOff, -1)
						const PrevTail = buffer.readi32(TileTail, TileOff)
						if PrevTail < 0 then
							buffer.writei32(TileHead, TileOff, NextBin)
						else
							buffer.writei32(BinNext, PrevTail * 4, NextBin)
						end
						buffer.writei32(TileTail, TileOff, NextBin)
						NextBin += 1
					end
				end
			end
		end

		ReadOff += Stride
	end

	return NextBin
end

-- Functions --

-- Texture cache + span drawing --

--[=[
	Gives back a copy of the texture with the face lighting multiplied in and alpha forced to 0xFF.
	Results sit in a small ring cache, so the same texture + light color is only shaded once.
	@param ActiveTex buffer -- unshaded RGBA source texels
	@param PackedColor number -- face light color (0xAABBGGRR)
	@param TexW number -- texture width in texels
	@param TexH number -- texture height in texels
	@return buffer -- the shaded texels (owned by the cache, don't write to it)
]=]
function TileRasterizerMath.GetShadedTexture(
	ActiveTex: buffer,
	PackedColor: number,
	TexW: number,
	TexH: number
): buffer
	const TotalBytes = TexW * TexH * 4
	const ShadeKey = bit32.band(PackedColor, 0x00FFFFFF)

	-- most calls hit the same slot as last time, so check that first
	if
		CachedSourceBufs[LastHitSlot] == ActiveTex
		and CachedShadeKeys[LastHitSlot] == ShadeKey
		and CachedByteLens[LastHitSlot] == TotalBytes
	then
		return CachedShadedBufs[LastHitSlot]
	end

	for SlotIdx = 1, CACHE_SLOT_COUNT do
		if
			CachedSourceBufs[SlotIdx] == ActiveTex
			and CachedShadeKeys[SlotIdx] == ShadeKey
			and CachedByteLens[SlotIdx] == TotalBytes
		then
			LastHitSlot = SlotIdx
			return CachedShadedBufs[SlotIdx]
		end
	end

	-- miss, so evict the next slot in the ring
	const TargetSlot = NextEvictSlot
	LastHitSlot = TargetSlot
	NextEvictSlot = if TargetSlot >= CACHE_SLOT_COUNT then 1 else TargetSlot + 1

	local OutBuf = CachedShadedBufs[TargetSlot]
	if buffer.len(OutBuf) < TotalBytes then
		OutBuf = buffer.create(TotalBytes)
		CachedShadedBufs[TargetSlot] = OutBuf
	end

	CachedSourceBufs[TargetSlot] = ActiveTex
	CachedShadeKeys[TargetSlot] = ShadeKey
	CachedByteLens[TargetSlot] = TotalBytes

	-- the +1 makes 255 map to 256, so (x * 256) >> 8 leaves full brightness untouched
	local ShadeR = bit32.band(PackedColor, 0xFF)
	local ShadeG = bit32.band(bit32.rshift(PackedColor, 8), 0xFF)
	local ShadeB = bit32.band(bit32.rshift(PackedColor, 16), 0xFF)
	ShadeR = if ShadeR > 0 then ShadeR + 1 else 0
	ShadeG = if ShadeG > 0 then ShadeG + 1 else 0
	ShadeB = if ShadeB > 0 then ShadeB + 1 else 0

	const LastByte = TotalBytes - 4
	if ShadeR >= 256 and ShadeG >= 256 and ShadeB >= 256 then
		-- fully lit, only the alpha needs touching
		for Off = 0, LastByte, 4 do
			buffer.writeu32(OutBuf, Off, bit32.bor(buffer.readu32(ActiveTex, Off), 0xFF000000))
		end
	elseif ShadeR == ShadeG and ShadeG == ShadeB then
		-- grey light: scale red+blue together and green on its own
		for Off = 0, LastByte, 4 do
			const TexCol = buffer.readu32(ActiveTex, Off)
			const OutRB = bit32.band(bit32.rshift(bit32.band(TexCol, 0x00FF00FF) * ShadeR, 8), 0x00FF00FF)
			const OutG = bit32.band(bit32.rshift(bit32.band(TexCol, 0x0000FF00) * ShadeR, 8), 0x0000FF00)
			buffer.writeu32(OutBuf, Off, bit32.bor(OutRB, OutG, 0xFF000000))
		end
	else
		-- colored light, per-channel
		for Off = 0, LastByte, 4 do
			const TexCol = buffer.readu32(ActiveTex, Off)
			const OutR = bit32.rshift(bit32.band(TexCol, 0xFF) * ShadeR, 8)
			const OutG = bit32.rshift(bit32.band(bit32.rshift(TexCol, 8), 0xFF) * ShadeG, 8)
			const OutB = bit32.rshift(bit32.band(bit32.rshift(TexCol, 16), 0xFF) * ShadeB, 8)
			buffer.writeu32(OutBuf, Off, bit32.bor(OutR, bit32.lshift(OutG, 8), bit32.lshift(OutB, 16), 0xFF000000))
		end
	end

	return OutBuf
end

--[=[
	Draws one perspective-correct scanline from a pre-shaded texture.
	We only do the real divide every few pixels and interpolate U/V linearly in between.
	The chunk gets shorter when 1/Z is changing quickly across the span.
	@param Span SpanDrawInput -- span endpoints, slopes, and the buffers to write into
]=]
function TileRasterizerMath.DrawPreShadedSpan(Span: SpanDrawInput)
	local BufferOffset = Span.StartOffset
	const EndOffset = Span.EndOffset
	local CurInvZ = Span.StartInvZ
	local CurUOverZ = Span.StartUOverZ
	local CurVOverZ = Span.StartVOverZ
	const InvZStepX = Span.InvZStepX
	const UOverZStepX = Span.UOverZStepX
	const VOverZStepX = Span.VOverZStepX
	const ShadedTex = Span.ShadedTex
	const TexW = Span.TexW
	const TexH = Span.TexH
	const TexWMask = Span.TexWMask
	const TexHMask = Span.TexHMask
	const SkipZTest = Span.SkipZTest
	const SkipZWrite = Span.SkipZWrite
	const PixelBuf = Span.PixelBuf
	const ZBuf = Span.ZBuf

	const DepthStart = 1 / CurInvZ
	local CurU = CurUOverZ * DepthStart
	local CurV = CurVOverZ * DepthStart
	const AbsZStepFar = math.abs(InvZStepX * SPAN_FAR_CHUNK)
	-- stay a hair inside the texture so floor() can never land on TexW / TexH
	const SafeMaxW = TexW - 1e-3
	const SafeMaxH = TexH - 1e-3
	const TexRowBytes = TexW * 4

	while BufferOffset <= EndOffset do
		const Remaining = ((EndOffset - BufferOffset) // 4) + 1
		const MaxChunk = if AbsZStepFar > SPAN_SLOPE_THRESHOLD * math.abs(CurInvZ)
			then SPAN_NEAR_CHUNK
			else SPAN_FAR_CHUNK
		const IsInterior = Remaining > MaxChunk
		const Chunk = if IsInterior then MaxChunk else Remaining

		local StepU, StepV = 0, 0
		local NextInvZ, NextUOverZ, NextVOverZ = CurInvZ, CurUOverZ, CurVOverZ
		local NextU, NextV, LastU, LastV = CurU, CurV, CurU, CurV

		if IsInterior then
			NextInvZ = CurInvZ + Chunk * InvZStepX
			NextUOverZ = CurUOverZ + Chunk * UOverZStepX
			NextVOverZ = CurVOverZ + Chunk * VOverZStepX
			const DepthEnd = 1 / NextInvZ
			NextU, NextV = NextUOverZ * DepthEnd, NextVOverZ * DepthEnd
			const InvChunk = if Chunk == SPAN_FAR_CHUNK then INV_SPAN_FAR_CHUNK else INV_SPAN_NEAR_CHUNK
			StepU, StepV = (NextU - CurU) * InvChunk, (NextV - CurV) * InvChunk
			LastU, LastV = NextU, NextV
		elseif Chunk > 1 then
			-- ragged tail at the end of the span, use the 1/n lookup table
			const EndSteps = Chunk - 1
			const EndDepth = 1 / (CurInvZ + EndSteps * InvZStepX)
			const EndU = (CurUOverZ + EndSteps * UOverZStepX) * EndDepth
			const EndV = (CurVOverZ + EndSteps * VOverZStepX) * EndDepth
			const InvSteps = buffer.readf64(InvStepsBuf, EndSteps * 8)
			StepU, StepV = (EndU - CurU) * InvSteps, (EndV - CurV) * InvSteps
			LastU, LastV = EndU, EndV
		end

		-- if the whole chunk is safely inside the texture we can skip the clamps
		const InBounds = (
			CurU >= 1e-3 and LastU >= 1e-3 and CurU <= SafeMaxW and LastU <= SafeMaxW
			and CurV >= 1e-3 and LastV >= 1e-3 and CurV <= SafeMaxH and LastV <= SafeMaxH
		)
		const ChunkEndOffset = BufferOffset + (Chunk - 1) * 4

		if SkipZTest and SkipZWrite and InBounds then
			for PxOff = BufferOffset, ChunkEndOffset, 4 do
				buffer.writeu32(PixelBuf, PxOff, buffer.readu32(ShadedTex, math.floor(CurV) * TexRowBytes + math.floor(CurU) * 4))
				CurU += StepU; CurV += StepV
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

-- Per-tile rasterizers --

--[=[
	Fills one untextured triangle into the tile scratch buffer.
	@param Tri TileTriInput -- edge equations, depth gradients and target buffers for this tile
]=]
function TileRasterizerMath.RasterizeUntexturedTile(Tri: TileTriInput)
	const TileW = Tri.TileW
	const TileH = Tri.TileH
	const TileRowStride = TileW * 4
	const MaxOffsetX = TileW - 1
	const ZOrigin = Tri.InvZOrigin
	const ZStepY = Tri.InvZStepY
	const InvZStepX = Tri.InvZStepX
	const PackedColor = Tri.PackedColor
	const TilePix = Tri.TilePixelBuf
	const TileZ = Tri.TileZBuf
	const SkipZTest = Tri.SkipZTest
	const SkipZWrite = Tri.SkipZWrite

	if Tri.FullCover then
		if SkipZTest and SkipZWrite then
			-- nothing to test, nothing to record: flat fill, unrolled 4 pixels at a time
			const TotalBytes = TileH * TileRowStride
			const UnrollLimit = TotalBytes - 16
			local Off = 0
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

		local RowInvZ = ZOrigin
		local RowOffset = 0
		if SkipZTest then
			for _ = 0, TileH - 1 do
				local CurZ = RowInvZ
				for Off = RowOffset, RowOffset + MaxOffsetX * 4, 4 do
					buffer.writef32(TileZ, Off, CurZ)
					buffer.writeu32(TilePix, Off, PackedColor)
					CurZ += InvZStepX
				end
				RowInvZ += ZStepY; RowOffset += TileRowStride
			end
			return
		end
		if SkipZWrite then
			for _ = 0, TileH - 1 do
				local CurZ = RowInvZ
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
			local CurZ = RowInvZ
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

	-- partial coverage, so walk the rows and find the span on each one
	local RowStart = if Tri.RowMin ~= nil then Tri.RowMin else 0
	local RowEnd = if Tri.RowMax ~= nil then Tri.RowMax else (TileH - 1)
	const ColMin = if Tri.ColMin ~= nil then Tri.ColMin else 0
	const ColMax = if Tri.ColMax ~= nil then Tri.ColMax else MaxOffsetX
	if Tri.RowMin == nil then
		RowStart, RowEnd = clampHorizontalRowBounds(Tri, RowStart, RowEnd)
		if RowStart > RowEnd then return end
	end

	local LX0, LStep0, LX1, LStep1, RX0, RStep0, RX1, RStep1 =
		computePartialEdgeSteppers(Tri, RowStart, ColMin, ColMax)
	local RowOffset = RowStart * TileRowStride
	local RowInvZ = ZOrigin + RowStart * ZStepY

	if SkipZTest and SkipZWrite then
		for _ = RowStart, RowEnd do
			const SpanS = math.max(ColMin, math.ceil(if LX0 > LX1 then LX0 else LX1))
			const SpanE = math.min(ColMax, math.floor(if RX0 < RX1 then RX0 else RX1))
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
			const SpanS = math.max(ColMin, math.ceil(if LX0 > LX1 then LX0 else LX1))
			const SpanE = math.min(ColMax, math.floor(if RX0 < RX1 then RX0 else RX1))
			if SpanS <= SpanE then
				local CurZ = RowInvZ + SpanS * InvZStepX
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
			const SpanS = math.max(ColMin, math.ceil(if LX0 > LX1 then LX0 else LX1))
			const SpanE = math.min(ColMax, math.floor(if RX0 < RX1 then RX0 else RX1))
			if SpanS <= SpanE then
				local CurZ = RowInvZ + SpanS * InvZStepX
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
		const SpanS = math.max(ColMin, math.ceil(if LX0 > LX1 then LX0 else LX1))
		const SpanE = math.min(ColMax, math.floor(if RX0 < RX1 then RX0 else RX1))
		if SpanS <= SpanE then
			local CurZ = RowInvZ + SpanS * InvZStepX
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

--[=[
	Fills one textured triangle into the tile scratch buffer, perspective-correct.
	@param Tri TileTriInput -- edge equations, UV setup, texture binding and target buffers
]=]
function TileRasterizerMath.RasterizeTexturedTile(Tri: TileTriInput)
	const TileW = Tri.TileW
	const TileH = Tri.TileH
	const TexW = Tri.TexWidth :: number
	const TexWMask = Tri.TexWMask :: number
	const TexHMask = Tri.TexHMask :: number
	const TexH = TexHMask + 1
	const ShadedTex = TileRasterizerMath.GetShadedTexture(Tri.ActiveTex :: buffer, Tri.PackedColor, TexW, TexH)

	const SU0, SV0 = Tri.SU0 :: number, Tri.SV0 :: number
	const SU1, SV1 = Tri.SU1 :: number, Tri.SV1 :: number
	const SU2, SV2 = Tri.SU2 :: number, Tri.SV2 :: number
	const UStepX = Tri.E0StepX * SU0 + Tri.E1StepX * SU1 + Tri.E2StepX * SU2
	const VStepX = Tri.E0StepX * SV0 + Tri.E1StepX * SV1 + Tri.E2StepX * SV2
	const UStepY = Tri.E0StepY * SU0 + Tri.E1StepY * SU1 + Tri.E2StepY * SU2 -- was SV2 here, typo
	const VStepY = Tri.E0StepY * SV0 + Tri.E1StepY * SV1 + Tri.E2StepY * SV2
	const UOrigin = Tri.E0 * SU0 + Tri.E1 * SU1 + Tri.E2 * SU2
	const VOrigin = Tri.E0 * SV0 + Tri.E1 * SV1 + Tri.E2 * SV2

	const TileRowBytes = TileW * 4
	const DxMax = TileW - 1
	const Span = SharedSpanCtx
	Span.InvZStepX = Tri.InvZStepX
	Span.UOverZStepX = UStepX
	Span.VOverZStepX = VStepX
	Span.ShadedTex = ShadedTex
	Span.TexW = TexW
	Span.TexH = TexH
	Span.TexWMask = TexWMask
	Span.TexHMask = TexHMask
	Span.SkipZTest = Tri.SkipZTest
	Span.SkipZWrite = Tri.SkipZWrite
	Span.PixelBuf = Tri.TilePixelBuf
	Span.ZBuf = Tri.TileZBuf

	if Tri.FullCover then
		local RowInvZ, RowU, RowV = Tri.InvZOrigin, UOrigin, VOrigin
		local TileRowOff = 0
		const EndDelta = DxMax * 4
		for _ = 0, TileH - 1 do
			Span.StartOffset = TileRowOff
			Span.EndOffset = TileRowOff + EndDelta
			Span.StartInvZ = RowInvZ
			Span.StartUOverZ = RowU
			Span.StartVOverZ = RowV
			TileRasterizerMath.DrawPreShadedSpan(Span)
			RowInvZ += Tri.InvZStepY; RowU += UStepY; RowV += VStepY
			TileRowOff += TileRowBytes
		end
		return
	end

	local RowStart = if Tri.RowMin ~= nil then Tri.RowMin else 0
	local RowEnd = if Tri.RowMax ~= nil then Tri.RowMax else (TileH - 1)
	const ColMin = if Tri.ColMin ~= nil then Tri.ColMin else 0
	const ColMax = if Tri.ColMax ~= nil then Tri.ColMax else DxMax
	if Tri.RowMin == nil then
		RowStart, RowEnd = clampHorizontalRowBounds(Tri, RowStart, RowEnd)
		if RowStart > RowEnd then return end
	end

	local LX0, LStep0, LX1, LStep1, RX0, RStep0, RX1, RStep1 =
		computePartialEdgeSteppers(Tri, RowStart, ColMin, ColMax)
	local TileRowOff = RowStart * TileRowBytes
	local RowInvZ = Tri.InvZOrigin + RowStart * Tri.InvZStepY
	local RowU = UOrigin + RowStart * UStepY
	local RowV = VOrigin + RowStart * VStepY

	for _ = RowStart, RowEnd do
		const SpanS = math.max(ColMin, math.ceil(if LX0 > LX1 then LX0 else LX1))
		const SpanE = math.min(ColMax, math.floor(if RX0 < RX1 then RX0 else RX1))
		if SpanS <= SpanE then
			Span.StartOffset = TileRowOff + SpanS * 4
			Span.EndOffset = TileRowOff + SpanE * 4
			Span.StartInvZ = RowInvZ + SpanS * Tri.InvZStepX
			Span.StartUOverZ = RowU + SpanS * UStepX
			Span.StartVOverZ = RowV + SpanS * VStepX
			TileRasterizerMath.DrawPreShadedSpan(Span)
		end
		LX0 += LStep0; LX1 += LStep1; RX0 += RStep0; RX1 += RStep1
		RowInvZ += Tri.InvZStepY; RowU += UStepY; RowV += VStepY
		TileRowOff += TileRowBytes
	end
end

-- Band rasterizer --

--[=[
	Rasterizes a worker's band: bins both triangle streams (32-byte untextured, 64-byte textured)
	into tiles, draws each tile with a conservative Hi-Z reject, and writes straight into
	`Input.BandPixelBuf`.
	@param Input BandRenderInput -- the two triangle streams, texture table, and the band to draw
]=]
function TileRasterizerMath.RasterizeBandDual(Input: BandRenderInput)
	const BandStartY, BandEndY = Input.BandStartY, Input.BandEndY
	const ActiveWidth, ActiveHeight = Input.ActiveWidth, Input.ActiveHeight
	if BandStartY > BandEndY or ActiveWidth <= 0 or ActiveHeight <= 0 then
		return
	end

	const BandPixelBuf = Input.BandPixelBuf
	const BandZBuf = Input.BandZBuf
	const ExportZ = BandZBuf ~= nil
	const BandHeight = BandEndY - BandStartY + 1
	const BandRowStride = ActiveWidth * 4
	const BandByteLength = BandHeight * BandRowStride

	-- no triangles at all, just clear the band and bail
	if Input.UntexBytes <= 0 and Input.TexBytes <= 0 then
		buffer.copy(BandPixelBuf, 0, BufferHelper.EnsureClearTemplate(BandByteLength), 0, BandByteLength)
		if BandZBuf then
			buffer.fill(BandZBuf, 0, 0, BandByteLength)
		end
		return
	end

	const TilesX = math.ceil(ActiveWidth / TILE_SIZE)
	const BandTilesY = math.ceil(BandHeight / TILE_SIZE)
	const TotalBandTiles = TilesX * BandTilesY

	-- 0xFF fill = every int32 reads back as -1, which we use for "no entry"
	buffer.fill(TileHead, 0, 0xFF, TotalBandTiles * 4)
	buffer.fill(TileTail, 0, 0xFF, TotalBandTiles * 4)

	local BinCursor = 0
	if Input.UntexBytes > 0 then
		BinCursor = binTriangleStream(Input.UntexBuf, Input.UntexBytes, false, TilesX, BandTilesY, BandStartY, BandEndY, ActiveWidth, BinCursor)
	end
	if Input.TexBytes > 0 then
		BinCursor = binTriangleStream(Input.TexBuf, Input.TexBytes, true, TilesX, BandTilesY, BandStartY, BandEndY, ActiveWidth, BinCursor)
	end
	if BinCursor <= 0 then
		-- triangles existed but none landed in this band
		buffer.copy(BandPixelBuf, 0, BufferHelper.EnsureClearTemplate(BandByteLength), 0, BandByteLength)
		if BandZBuf then
			buffer.fill(BandZBuf, 0, 0, BandByteLength)
		end
		return
	end

	const TexW = Input.TextureWidth
	const TexH = Input.TextureHeight
	const TexWMask = TexW - 1
	const TexHMask = TexH - 1
	const UntexBuf, TexBuf = Input.UntexBuf, Input.TexBuf
	const TextureBuffers = Input.TextureBuffers
	const ClearStripTemplate = BufferHelper.EnsureClearTemplate(TILE_SIZE * BandRowStride)
	const Tri = SharedTriCtx
	Tri.TilePixelBuf = TilePixelBuf
	Tri.TileZBuf = TileZBuf
	Tri.TexWidth = TexW
	Tri.TexWMask = TexWMask
	Tri.TexHMask = TexHMask

	for Ty = 0, BandTilesY - 1 do
		const TileY0 = BandStartY + Ty * TILE_SIZE
		const TileH = math.min(TILE_SIZE, BandEndY - TileY0 + 1)
		const DyMax = TileH - 1
		const TileY1 = TileY0 + DyMax
		const RowTileBase = Ty * TilesX
		const BandStripOff = (TileY0 - BandStartY) * BandRowStride

		-- whole row of tiles empty? clear it in one copy and move on
		local RowAnyEntry = false
		for Tx = 0, TilesX - 1 do
			if buffer.readi32(TileHead, (RowTileBase + Tx) * 4) >= 0 then
				RowAnyEntry = true
				break
			end
		end
		if not RowAnyEntry then
			buffer.copy(BandPixelBuf, BandStripOff, ClearStripTemplate, 0, TileH * BandRowStride)
			if BandZBuf then
				buffer.fill(BandZBuf, BandStripOff, 0, TileH * BandRowStride)
			end
			continue
		end

		for Tx = 0, TilesX - 1 do
			const TileX0 = Tx * TILE_SIZE
			const TileW = math.min(TILE_SIZE, ActiveWidth - TileX0)
			const TileRowBytes = TileW * 4
			const FirstEntry = buffer.readi32(TileHead, (RowTileBase + Tx) * 4)
			if FirstEntry < 0 then
				local DstOff = BandStripOff + TileX0 * 4
				if BandZBuf then
					for _ = 0, TileH - 1 do
						buffer.copy(BandPixelBuf, DstOff, TileClearTemplate, 0, TileRowBytes)
						buffer.fill(BandZBuf, DstOff, 0, TileRowBytes)
						DstOff += BandRowStride
					end
				else
					for _ = 0, TileH - 1 do
						buffer.copy(BandPixelBuf, DstOff, TileClearTemplate, 0, TileRowBytes)
						DstOff += BandRowStride
					end
				end
				continue
			end

			const DxMax = TileW - 1
			const TileX1 = TileX0 + DxMax
			const TileBytes = TileRowBytes * TileH
			local HasDrawnInTile = false
			-- Hi-Z bounds for this tile, in 1/Z (bigger = closer)
			local TileMinZ, TileMaxZ = 0, 0
			local EntryIdx = FirstEntry

			Tri.TileW = TileW
			Tri.TileH = TileH

			while EntryIdx >= 0 do
				const PackedRef = buffer.readu32(BinTriRef, EntryIdx * 4)
				const IsTex = bit32.btest(PackedRef, TEXTURED_FLAG_BIT)
				const TriOff = bit32.band(PackedRef, OFFSET_VALUE_MASK)
				EntryIdx = buffer.readi32(BinNext, EntryIdx * 4)

				const SrcBuf = if IsTex then TexBuf else UntexBuf
				const V1Off = if IsTex then TriOff + 16 else TriOff + 8
				const V2Off = if IsTex then TriOff + 32 else TriOff + 16
				const V0X, V0Y, SInvZ0 = buffer.readi16(SrcBuf, TriOff), buffer.readi16(SrcBuf, TriOff + 2), buffer.readf32(SrcBuf, TriOff + 4)
				const V1X, V1Y, SInvZ1 = buffer.readi16(SrcBuf, V1Off), buffer.readi16(SrcBuf, V1Off + 2), buffer.readf32(SrcBuf, V1Off + 4)
				const V2X, V2Y, SInvZ2 = buffer.readi16(SrcBuf, V2Off), buffer.readi16(SrcBuf, V2Off + 2), buffer.readf32(SrcBuf, V2Off + 4)

				const E0StepX, E1StepX, E2StepX = V2Y - V1Y, V0Y - V2Y, V1Y - V0Y
				const E0StepY, E1StepY, E2StepY = V1X - V2X, V2X - V0X, V0X - V1X
				const E0 = (TileX0 - V1X) * E0StepX + (TileY0 - V1Y) * E0StepY
				const E1 = (TileX0 - V2X) * E1StepX + (TileY0 - V2Y) * E1StepY
				const E2 = (TileX0 - V0X) * E2StepX + (TileY0 - V0Y) * E2StepY

				-- best-case edge value anywhere in the tile; if any edge is negative even there, the tri misses the tile
				const MaxE0 = E0 + (if E0StepX > 0 then DxMax * E0StepX else 0) + (if E0StepY > 0 then DyMax * E0StepY else 0)
				const MaxE1 = E1 + (if E1StepX > 0 then DxMax * E1StepX else 0) + (if E1StepY > 0 then DyMax * E1StepY else 0)
				const MaxE2 = E2 + (if E2StepX > 0 then DxMax * E2StepX else 0) + (if E2StepY > 0 then DyMax * E2StepY else 0)
				if MaxE0 < 0 or MaxE1 < 0 or MaxE2 < 0 then
					continue
				end

				const InvZOrigin = E0 * SInvZ0 + E1 * SInvZ1 + E2 * SInvZ2
				const InvZStepX = E0StepX * SInvZ0 + E1StepX * SInvZ1 + E2StepX * SInvZ2
				const InvZStepY = E0StepY * SInvZ0 + E1StepY * SInvZ1 + E2StepY * SInvZ2
				const TriTileMaxZ = InvZOrigin
					+ (if InvZStepX > 0 then DxMax * InvZStepX else 0)
					+ (if InvZStepY > 0 then DyMax * InvZStepY else 0)

				-- even this triangle's closest point is behind something already covering the whole tile
				if TriTileMaxZ <= TileMinZ then
					continue
				end

				const TriMinX, TriMaxX = math.min(V0X, V1X, V2X), math.max(V0X, V1X, V2X)
				const TriMinY, TriMaxY = math.min(V0Y, V1Y, V2Y), math.max(V0Y, V1Y, V2Y)
				local FullCover = false
				if TriMinX <= TileX0 and TriMaxX >= TileX1 and TriMinY <= TileY0 and TriMaxY >= TileY1 then
					const MinE0 = E0 + (if E0StepX < 0 then DxMax * E0StepX else 0) + (if E0StepY < 0 then DyMax * E0StepY else 0)
					const MinE1 = E1 + (if E1StepX < 0 then DxMax * E1StepX else 0) + (if E1StepY < 0 then DyMax * E1StepY else 0)
					const MinE2 = E2 + (if E2StepX < 0 then DxMax * E2StepX else 0) + (if E2StepY < 0 then DyMax * E2StepY else 0)
					FullCover = (MinE0 >= 0 and MinE1 >= 0 and MinE2 >= 0)
				end

				const HasMoreEntries = (EntryIdx >= 0)
				const TriTileMinZ = if HasDrawnInTile or FullCover
					then (InvZOrigin + (if InvZStepX < 0 then DxMax * InvZStepX else 0) + (if InvZStepY < 0 then DyMax * InvZStepY else 0))
					else 0
				-- first thing drawn in a tile has nothing to be tested against
				const SkipZTest = if not HasDrawnInTile then true else (TriTileMinZ > TileMaxZ)
				if not HasDrawnInTile then
					if not FullCover then
						buffer.copy(TilePixelBuf, 0, TileClearTemplate, 0, TileBytes)
					end
					if (HasMoreEntries or ExportZ) and not FullCover then
						buffer.fill(TileZBuf, 0, 0, TileBytes)
					end
					HasDrawnInTile = true
				end

				Tri.FullCover = FullCover
				Tri.SkipZTest = SkipZTest
				Tri.SkipZWrite = (not HasMoreEntries) and (not ExportZ)
				Tri.E0, Tri.E1, Tri.E2 = E0, E1, E2
				Tri.E0StepX, Tri.E1StepX, Tri.E2StepX = E0StepX, E1StepX, E2StepX
				Tri.E0StepY, Tri.E1StepY, Tri.E2StepY = E0StepY, E1StepY, E2StepY
				Tri.SInvZ0, Tri.SInvZ1, Tri.SInvZ2 = SInvZ0, SInvZ1, SInvZ2
				Tri.InvZOrigin, Tri.InvZStepX, Tri.InvZStepY = InvZOrigin, InvZStepX, InvZStepY
				Tri.RowMin = math.max(0, TriMinY - TileY0)
				Tri.RowMax = math.min(DyMax, TriMaxY - TileY0)
				Tri.ColMin = math.max(0, TriMinX - TileX0)
				Tri.ColMax = math.min(DxMax, TriMaxX - TileX0)

				if not IsTex then
					Tri.PackedColor = buffer.readu32(UntexBuf, TriOff + 24)
					TileRasterizerMath.RasterizeUntexturedTile(Tri)
				else
					const ActiveTex = TextureBuffers[buffer.readu32(TexBuf, TriOff + 52)]
					Tri.PackedColor = buffer.readu32(TexBuf, TriOff + 48)
					if ActiveTex then
						Tri.ActiveTex = ActiveTex
						Tri.SU0 = buffer.readf32(TexBuf, TriOff + 8) * TexW
						Tri.SV0 = buffer.readf32(TexBuf, TriOff + 12) * TexH
						Tri.SU1 = buffer.readf32(TexBuf, TriOff + 24) * TexW
						Tri.SV1 = buffer.readf32(TexBuf, TriOff + 28) * TexH
						Tri.SU2 = buffer.readf32(TexBuf, TriOff + 40) * TexW
						Tri.SV2 = buffer.readf32(TexBuf, TriOff + 44) * TexH
						TileRasterizerMath.RasterizeTexturedTile(Tri)
					else
						-- texture id isn't registered, fall back to a flat color so it's at least visible
						TileRasterizerMath.RasterizeUntexturedTile(Tri)
					end
				end

				if TriTileMaxZ > TileMaxZ then TileMaxZ = TriTileMaxZ end
				if FullCover and TriTileMinZ > TileMinZ then TileMinZ = TriTileMinZ end
			end

			-- copy the finished tile into the band, one row at a time
			local DstOff = BandStripOff + TileX0 * 4
			if HasDrawnInTile then
				local SrcOff = 0
				if BandZBuf then
					for _ = 0, TileH - 1 do
						buffer.copy(BandPixelBuf, DstOff, TilePixelBuf, SrcOff, TileRowBytes)
						buffer.copy(BandZBuf, DstOff, TileZBuf, SrcOff, TileRowBytes)
						SrcOff += TileRowBytes
						DstOff += BandRowStride
					end
				else
					for _ = 0, TileH - 1 do
						buffer.copy(BandPixelBuf, DstOff, TilePixelBuf, SrcOff, TileRowBytes)
						SrcOff += TileRowBytes
						DstOff += BandRowStride
					end
				end
			else
				if BandZBuf then
					for _ = 0, TileH - 1 do
						buffer.copy(BandPixelBuf, DstOff, TileClearTemplate, 0, TileRowBytes)
						buffer.fill(BandZBuf, DstOff, 0, TileRowBytes)
						DstOff += BandRowStride
					end
				else
					for _ = 0, TileH - 1 do
						buffer.copy(BandPixelBuf, DstOff, TileClearTemplate, 0, TileRowBytes)
						DstOff += BandRowStride
					end
				end
			end
		end
	end
end

return TileRasterizerMath