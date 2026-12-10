--!strict
--!optimize 2

--[=[
	@class TileBinningHelper
	Reverse head-prepend tile binner with single-buffer 8B linked-list entries and
	precomputed 80B/128B multi-tile triangle setup caches.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Libraries --
const RenderConfig = require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Configs"):WaitForChild("RenderConfig"))

-- Configs --
const TILE_SIZE = RenderConfig.RasterTileSize :: number
const TILE_MAX_DELTA = TILE_SIZE - 1 :: number
const TILE_ODD_MAX_DELTA_Y = math.max(0, TILE_SIZE - 2) :: number
const TILE_FIELD_MAX_DELTA_Y = math.max(0, TILE_SIZE - 4) :: number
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
const CHUNK_STRIDE = 64 :: number
const CHUNK_CAPACITY = 14 :: number
const MAX_CHUNKS = math.ceil(MAX_BIN_ENTRIES / CHUNK_CAPACITY) + MAX_TILES :: number
const SETUP_UNTEX_STRIDE = 64 :: number
const SETUP_TEX_STRIDE = 128 :: number
const INITIAL_CHUNKS = math.min(RenderConfig.InitialTileBinChunks or 1536, MAX_CHUNKS) :: number
const INITIAL_SETUP_UNTEX = math.min(RenderConfig.InitialTileSetupUntex or 768, 8192) :: number
const INITIAL_SETUP_TEX = math.min(RenderConfig.InitialTileSetupTex or 256, 4096) :: number
const MAX_SETUP_UNTEX = 8192 :: number
const MAX_SETUP_TEX = 4096 :: number

-- Variables --
-- Lazily allocated on first rasterize call (0 B on unused module load).
local AllocatedTiles = 0 :: number
local AllocatedChunks = 0 :: number
local AllocatedSetupUntex = 0 :: number
local AllocatedSetupTex = 0 :: number

-- Buffers
local TileHead = buffer.create(0) :: buffer
local BinEntries = buffer.create(0) :: buffer
local SetupUntexBuf = buffer.create(0) :: buffer
local SetupTexBuf = buffer.create(0) :: buffer

-- Tables --
local TileBinningHelper = {
	TileHead = TileHead,
	BinEntries = BinEntries,
	SetupUntexBuf = SetupUntexBuf,
	SetupTexBuf = SetupTexBuf,
	TexturedFlagBit = TEXTURED_FLAG_BIT,
	SetupFlagBit = SETUP_FLAG_BIT,
	OffsetValueMask = OFFSET_VALUE_MASK,
	ChunkStride = CHUNK_STRIDE,
	ChunkCapacity = CHUNK_CAPACITY,
	SetupUntexStride = SETUP_UNTEX_STRIDE,
}

-- Local Functions --
local function GrowBinEntries(MinChunks: number)
	local NewChunks = math.max(AllocatedChunks * 2, INITIAL_CHUNKS) :: number
	while NewChunks < MinChunks and NewChunks < MAX_CHUNKS do
		NewChunks *= 2
	end
	NewChunks = math.min(NewChunks, MAX_CHUNKS)
	const NextBuf = buffer.create(NewChunks * CHUNK_STRIDE)
	if AllocatedChunks > 0 then
		buffer.copy(NextBuf, 0, BinEntries, 0, AllocatedChunks * CHUNK_STRIDE)
	end
	BinEntries, AllocatedChunks = NextBuf, NewChunks
	TileBinningHelper.BinEntries = NextBuf
end

local function EnsureSetupUntex(Slot: number)
	if Slot < AllocatedSetupUntex then return end
	const NewCap = math.min(MAX_SETUP_UNTEX, math.max(INITIAL_SETUP_UNTEX, AllocatedSetupUntex * 2)) :: number
	const NextBuf = buffer.create(NewCap * SETUP_UNTEX_STRIDE)
	if AllocatedSetupUntex > 0 then
		buffer.copy(NextBuf, 0, SetupUntexBuf, 0, AllocatedSetupUntex * SETUP_UNTEX_STRIDE)
	end
	SetupUntexBuf, AllocatedSetupUntex = NextBuf, NewCap
	TileBinningHelper.SetupUntexBuf = NextBuf
end

local function EnsureSetupTex(Slot: number)
	if Slot < AllocatedSetupTex then return end
	const NewCap = math.min(MAX_SETUP_TEX, math.max(INITIAL_SETUP_TEX, AllocatedSetupTex * 2)) :: number
	const NextBuf = buffer.create(NewCap * SETUP_TEX_STRIDE)
	if AllocatedSetupTex > 0 then
		buffer.copy(NextBuf, 0, SetupTexBuf, 0, AllocatedSetupTex * SETUP_TEX_STRIDE)
	end
	SetupTexBuf, AllocatedSetupTex = NextBuf, NewCap
	TileBinningHelper.SetupTexBuf = NextBuf
end

local function LinkTriangleToTiles(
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
	NextBinIn: number,
	TargetRem: number,
	StepMask: number,
	TileDeltaY: number
): number
	local NextBin = NextBinIn :: number
	if TxMax <= TxMin and TyMax <= TyMin then
		const TileOff = (TyMin * TilesX + TxMin) * 4 :: number
		const HeadChunk = buffer.readi32(TileHead, TileOff) :: number
		if HeadChunk >= 0 then
			const HeadBase = HeadChunk * CHUNK_STRIDE :: number
			const SlotCount = buffer.readu32(BinEntries, HeadBase + 4) :: number
			if SlotCount < CHUNK_CAPACITY then
				buffer.writeu32(BinEntries, HeadBase + 8 + SlotCount * 4, PackedRef)
				buffer.writeu32(BinEntries, HeadBase + 4, SlotCount + 1)
				return NextBin
			end
		end
		if NextBin >= MAX_CHUNKS then
			return NextBin
		end
		if NextBin >= AllocatedChunks then
			GrowBinEntries(NextBin + 1)
		end
		const NewBase = NextBin * CHUNK_STRIDE :: number
		buffer.writei32(BinEntries, NewBase, HeadChunk)
		buffer.writeu32(BinEntries, NewBase + 4, 1)
		buffer.writeu32(BinEntries, NewBase + 8, PackedRef)
		buffer.writei32(TileHead, TileOff, NextBin)
		return NextBin + 1
	end

	const StartTileX = (TxMin * TILE_SIZE) :: number
	const RawStartTileY = (BandStartY + TyMin * TILE_SIZE) :: number
	const StartTileY = (RawStartTileY + bit32.band(TargetRem - RawStartTileY, StepMask)) :: number
	const C0 = (if E0StepX > 0 then TILE_MAX_DELTA * E0StepX else 0)
		+ (if E0StepY > 0 then TileDeltaY * E0StepY else 0) :: number
	const C1 = (if E1StepX > 0 then TILE_MAX_DELTA * E1StepX else 0)
		+ (if E1StepY > 0 then TileDeltaY * E1StepY else 0) :: number
	const C2 = (if E2StepX > 0 then TILE_MAX_DELTA * E2StepX else 0)
		+ (if E2StepY > 0 then TileDeltaY * E2StepY else 0) :: number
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
				const TileOff = (RowTileBase + Tx) * 4 :: number
				const HeadChunk = buffer.readi32(TileHead, TileOff) :: number
				local Appended = false :: boolean
				if HeadChunk >= 0 then
					const HeadBase = HeadChunk * CHUNK_STRIDE :: number
					const SlotCount = buffer.readu32(BinEntries, HeadBase + 4) :: number
					if SlotCount < CHUNK_CAPACITY then
						buffer.writeu32(BinEntries, HeadBase + 8 + SlotCount * 4, PackedRef)
						buffer.writeu32(BinEntries, HeadBase + 4, SlotCount + 1)
						Appended = true
					end
				end
				if not Appended then
					if NextBin >= MAX_CHUNKS then
						return NextBin
					end
					if NextBin >= AllocatedChunks then
						GrowBinEntries(NextBin + 1)
					end
					const NewBase = NextBin * CHUNK_STRIDE :: number
					buffer.writei32(BinEntries, NewBase, HeadChunk)
					buffer.writeu32(BinEntries, NewBase + 4, 1)
					buffer.writeu32(BinEntries, NewBase + 8, PackedRef)
					buffer.writei32(TileHead, TileOff, NextBin)
					NextBin += 1
				end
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
	Ensures `TileHead` and `BinEntries` capacity and resets `TileCount` tile headers to `-1`.
	@param TileCount number -- Active number of tiles in the band grid.
	@return buffer -- Reset `TileHead` `i32` buffer.
]=]
function TileBinningHelper.ResetTileHeaders(TileCount: number): buffer
	const NeededTiles = math.max(TileCount, MAX_TILES) :: number
	if AllocatedTiles < NeededTiles then
		TileHead = buffer.create(NeededTiles * 4)
		AllocatedTiles = NeededTiles
		TileBinningHelper.TileHead = TileHead
	end
	if AllocatedChunks == 0 then
		BinEntries = buffer.create(INITIAL_CHUNKS * CHUNK_STRIDE)
		AllocatedChunks = INITIAL_CHUNKS
		TileBinningHelper.BinEntries = BinEntries
	end
	buffer.fill(TileHead, 0, 0xFF, TileCount * 4)
	return TileHead
end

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
	@param FieldPhase number? -- Optional interlace field phase (`0` -> `Y % 4 == 1`, `1` -> `Y % 4 == 3`; `nil` -> all odd rows).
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
	BandWorkDiff: buffer?,
	FieldPhase: number?
): number
	const StepMask = (if FieldPhase ~= nil then 3 else 1) :: number
	const TargetRem = (if FieldPhase == 1 then 3 else 1) :: number
	const TileDeltaY = (if FieldPhase ~= nil then TILE_FIELD_MAX_DELTA_Y else TILE_ODD_MAX_DELTA_Y) :: number
	const MaxXLimit = (ActiveWidth - 1) :: number
	local NextBin = BinCursor :: number
	local NextSetup = 0 :: number
	local ReadOff = (ByteCount - UNTEXTURED_STRIDE) :: number

	while ReadOff >= 0 do
		const V0X, V0Y = buffer.readi16(StreamBuf, ReadOff), buffer.readi16(StreamBuf, ReadOff + 2)
		const V1X, V1Y = buffer.readi16(StreamBuf, ReadOff + 8), buffer.readi16(StreamBuf, ReadOff + 10)
		const V2X, V2Y = buffer.readi16(StreamBuf, ReadOff + 16), buffer.readi16(StreamBuf, ReadOff + 18)

		const TriMinX, TriMaxX = math.min(V0X, V1X, V2X), math.max(V0X, V1X, V2X)
		const TriMinY, TriMaxY = math.min(V0Y, V1Y, V2Y), math.max(V0Y, V1Y, V2Y)
		const MinX, MaxX = math.max(0, TriMinX), math.min(MaxXLimit, TriMaxX)
		const MinY, MaxY = math.max(BandStartY, TriMinY), math.min(BandEndY, TriMaxY)
		const StartClamped = (if MinY > 0 then MinY else 0) :: number
		const FirstOddY = (StartClamped + bit32.band(TargetRem - StartClamped, StepMask)) :: number
		const LastOddY = (MaxY - bit32.band(MaxY - TargetRem, StepMask)) :: number

		if MinX > MaxX or FirstOddY > LastOddY then
			ReadOff -= UNTEXTURED_STRIDE
			continue
		end

		if BandWorkDiff ~= nil then
			const Cost = math.floor((MaxX - MinX + 1) * 0.5 * UNTEX_SPAN_WEIGHT + UNTEX_BASE_COST) :: number
			const SOff, EOff = (FirstOddY - BandStartY) * 4, (LastOddY - BandStartY + 1) * 4
			buffer.writei32(BandWorkDiff, SOff, buffer.readi32(BandWorkDiff, SOff) + Cost)
			buffer.writei32(BandWorkDiff, EOff, buffer.readi32(BandWorkDiff, EOff) - Cost)
		end
		const TxMin, TxMax = MinX // TILE_SIZE, MaxX // TILE_SIZE
		const TyMin = (FirstOddY - BandStartY) // TILE_SIZE :: number
		const TyMax = math.min(BandTilesY - 1, (LastOddY - BandStartY) // TILE_SIZE) :: number
		const IsMultiTile = (TxMax > TxMin or TyMax > TyMin) :: boolean

		local PackedRef = ReadOff :: number
		const E0StepX, E1StepX, E2StepX = V2Y - V1Y, V0Y - V2Y, V1Y - V0Y
		const E0StepY, E1StepY, E2StepY = V1X - V2X, V2X - V0X, V0X - V1X

		if IsMultiTile and NextSetup < MAX_SETUP_UNTEX and TriMinX >= -16000 and TriMaxX <= 16000 and TriMinY >= -16000 and TriMaxY <= 16000 then
			if NextSetup >= AllocatedSetupUntex then
				EnsureSetupUntex(NextSetup)
			end
			const SOff = NextSetup * SETUP_UNTEX_STRIDE :: number
			const SInvZ0 = buffer.readf32(StreamBuf, ReadOff + 4) :: number
			const SInvZ1 = buffer.readf32(StreamBuf, ReadOff + 12) :: number
			const SInvZ2 = buffer.readf32(StreamBuf, ReadOff + 20) :: number
			const Area = (V2X - V0X) * (V1Y - V0Y) - (V2Y - V0Y) * (V1X - V0X) :: number
			buffer.writei16(SetupUntexBuf, SOff, E0StepX)
			buffer.writei16(SetupUntexBuf, SOff + 2, E1StepX)
			buffer.writei16(SetupUntexBuf, SOff + 4, E2StepX)
			buffer.writei16(SetupUntexBuf, SOff + 6, E0StepY)
			buffer.writei16(SetupUntexBuf, SOff + 8, E1StepY)
			buffer.writei16(SetupUntexBuf, SOff + 10, E2StepY)
			buffer.writei32(SetupUntexBuf, SOff + 12, -V1X * E0StepX - V1Y * E0StepY)
			buffer.writei32(SetupUntexBuf, SOff + 16, -V2X * E1StepX - V2Y * E1StepY)
			buffer.writei32(SetupUntexBuf, SOff + 20, -V0X * E2StepX - V0Y * E2StepY)
			buffer.writei16(SetupUntexBuf, SOff + 24, V0X)
			buffer.writei16(SetupUntexBuf, SOff + 26, V0Y)
			buffer.writei16(SetupUntexBuf, SOff + 28, TriMinX)
			buffer.writei16(SetupUntexBuf, SOff + 30, TriMaxX)
			buffer.writei16(SetupUntexBuf, SOff + 32, TriMinY)
			buffer.writei16(SetupUntexBuf, SOff + 34, TriMaxY)
			buffer.writeu32(SetupUntexBuf, SOff + 36, buffer.readu32(StreamBuf, ReadOff + 24))
			buffer.writef64(SetupUntexBuf, SOff + 40, Area * SInvZ0)
			buffer.writef64(SetupUntexBuf, SOff + 48, E0StepX * SInvZ0 + E1StepX * SInvZ1 + E2StepX * SInvZ2)
			buffer.writef64(SetupUntexBuf, SOff + 56, E0StepY * SInvZ0 + E1StepY * SInvZ1 + E2StepY * SInvZ2)
			PackedRef = bit32.bor(SETUP_FLAG_BIT, SOff)
			NextSetup += 1
		end

		NextBin = LinkTriangleToTiles(
			TxMin, TxMax, TyMin, TyMax, TilesX, BandStartY,
			V0X, V0Y, V1X, V1Y, V2X, V2Y,
			E0StepX, E1StepX, E2StepX, E0StepY, E1StepY, E2StepY,
			PackedRef, NextBin, TargetRem, StepMask, TileDeltaY
		)
		if NextBin >= MAX_CHUNKS then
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
	@param FieldPhase number? -- Optional interlace field phase (`0` -> `Y % 4 == 1`, `1` -> `Y % 4 == 3`; `nil` -> all odd rows).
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
	BandWorkDiff: buffer?,
	FieldPhase: number?
): number
	const StepMask = (if FieldPhase ~= nil then 3 else 1) :: number
	const TargetRem = (if FieldPhase == 1 then 3 else 1) :: number
	const TileDeltaY = (if FieldPhase ~= nil then TILE_FIELD_MAX_DELTA_Y else TILE_ODD_MAX_DELTA_Y) :: number
	const MaxXLimit = (ActiveWidth - 1) :: number
	local NextBin = BinCursor :: number
	local NextSetup = 0 :: number
	local ReadOff = (ByteCount - TEXTURED_STRIDE) :: number

	while ReadOff >= 0 do
		const V0X, V0Y = buffer.readi16(StreamBuf, ReadOff), buffer.readi16(StreamBuf, ReadOff + 2)
		const V1X, V1Y = buffer.readi16(StreamBuf, ReadOff + 16), buffer.readi16(StreamBuf, ReadOff + 18)
		const V2X, V2Y = buffer.readi16(StreamBuf, ReadOff + 32), buffer.readi16(StreamBuf, ReadOff + 34)

		const TriMinX, TriMaxX = math.min(V0X, V1X, V2X), math.max(V0X, V1X, V2X)
		const TriMinY, TriMaxY = math.min(V0Y, V1Y, V2Y), math.max(V0Y, V1Y, V2Y)
		const MinX, MaxX = math.max(0, TriMinX), math.min(MaxXLimit, TriMaxX)
		const MinY, MaxY = math.max(BandStartY, TriMinY), math.min(BandEndY, TriMaxY)
		const StartClamped = (if MinY > 0 then MinY else 0) :: number
		const FirstOddY = (StartClamped + bit32.band(TargetRem - StartClamped, StepMask)) :: number
		const LastOddY = (MaxY - bit32.band(MaxY - TargetRem, StepMask)) :: number

		if MinX > MaxX or FirstOddY > LastOddY then
			ReadOff -= TEXTURED_STRIDE
			continue
		end

		if BandWorkDiff ~= nil then
			const Cost = math.floor((MaxX - MinX + 1) * 0.5 * TEX_SPAN_WEIGHT + TEX_BASE_COST) :: number
			const SOff, EOff = (FirstOddY - BandStartY) * 4, (LastOddY - BandStartY + 1) * 4
			buffer.writei32(BandWorkDiff, SOff, buffer.readi32(BandWorkDiff, SOff) + Cost)
			buffer.writei32(BandWorkDiff, EOff, buffer.readi32(BandWorkDiff, EOff) - Cost)
		end
		const TxMin, TxMax = MinX // TILE_SIZE, MaxX // TILE_SIZE
		const TyMin = (FirstOddY - BandStartY) // TILE_SIZE :: number
		const TyMax = math.min(BandTilesY - 1, (LastOddY - BandStartY) // TILE_SIZE) :: number
		const IsMultiTile = (TxMax > TxMin or TyMax > TyMin) :: boolean

		local PackedRef = bit32.bor(TEXTURED_FLAG_BIT, ReadOff) :: number
		const E0StepX, E1StepX, E2StepX = V2Y - V1Y, V0Y - V2Y, V1Y - V0Y
		const E0StepY, E1StepY, E2StepY = V1X - V2X, V2X - V0X, V0X - V1X

		if IsMultiTile and NextSetup < MAX_SETUP_TEX and TriMinX >= -16000 and TriMaxX <= 16000 and TriMinY >= -16000 and TriMaxY <= 16000 then
			if NextSetup >= AllocatedSetupTex then
				EnsureSetupTex(NextSetup)
			end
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

		NextBin = LinkTriangleToTiles(
			TxMin, TxMax, TyMin, TyMax, TilesX, BandStartY,
			V0X, V0Y, V1X, V1Y, V2X, V2Y,
			E0StepX, E1StepX, E2StepX, E0StepY, E1StepY, E2StepY,
			PackedRef, NextBin, TargetRem, StepMask, TileDeltaY
		)
		if NextBin >= MAX_CHUNKS then
			return NextBin
		end

		ReadOff -= TEXTURED_STRIDE
	end

	return NextBin
end

return TileBinningHelper
