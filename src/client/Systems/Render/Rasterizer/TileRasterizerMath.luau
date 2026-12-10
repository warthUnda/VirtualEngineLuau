--!strict
--!optimize 2

--[=[
	@class TileRasterizerMath
	Cache-resident `32x32` tile software rasterizer preserving `VirtualEngine`'s
	transparent sky clear (`0`) and optional Z-buffer export.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Libraries --
const RenderConfig = require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Configs"):WaitForChild("RenderConfig"))
const TileBinningHelper = require(script.Parent:WaitForChild("TileBinningHelper"))
const TileEntryEvalHelper = require(script.Parent:WaitForChild("TileEntryEvalHelper"))
const RasterInfoBuffer = require(script.Parent:WaitForChild("RasterInfoBuffer"))
const QuadRendererHelper = require(script.Parent.Parent:WaitForChild("QuadRenderer"):WaitForChild("QuadRendererHelper"))

-- Configs --
const TILE_SIZE = RenderConfig.RasterTileSize :: number
const TILE_ODD_ROWS = math.max(1, TILE_SIZE // 2) :: number
const MAX_WIDTH = RenderConfig.RenderWidth :: number
const MAX_HEIGHT = RenderConfig.RenderHeight :: number
const UNTEXTURED_STRIDE = RenderConfig.UntexturedBufferLayoutSize :: number
const TEXTURED_STRIDE = RenderConfig.RenderBufferLayoutSize :: number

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
	BandInfoBuf: buffer?,
	SpriteBuf: buffer?,
	SpriteCount: number?,
	FieldPhase: number?,
}

-- Variables --
local StripZBuf: buffer? = nil

-- Buffers
-- TilePixelBuf/TileZBuf/StripZBuf store only packed odd scanlines (50% L1 footprint).
const TilePixelBuf = buffer.create(TILE_SIZE * TILE_ODD_ROWS * 4) :: buffer
const TileZBuf = buffer.create(TILE_SIZE * TILE_ODD_ROWS * 4) :: buffer
const BandWorkDiff = buffer.create((MAX_HEIGHT + 1) * 4) :: buffer

-- Tables --
local TileRasterizerMath = {
	TileSize = TILE_SIZE,
	UntexturedStride = UNTEXTURED_STRIDE,
	TexturedStride = TEXTURED_STRIDE,
}

-- Local Functions --
local function EnsureStripZBuf(MinBytes: number): buffer
	local Buf = StripZBuf
	if Buf == nil or buffer.len(Buf) < MinBytes then
		Buf = buffer.create(math.max(MinBytes, MAX_WIDTH * TILE_ODD_ROWS * 4))
		StripZBuf = Buf
	end
	return Buf
end

local function RasterizeEmptyBandSprites(
	BandPixelBuf: buffer,
	BandFirstY: number,
	BandRowStride: number,
	BandStartY: number,
	BandEndY: number,
	BandTilesY: number,
	ActiveWidth: number,
	TexW: number,
	TextureBuffers: { [number]: buffer },
	SpriteBuf: buffer?,
	SpriteCount: number,
	InlineSprites: boolean,
	FieldPhase: number?,
	StepShift: number,
	StepMask: number,
	TargetRem: number
)
	if not InlineSprites or SpriteBuf == nil then
		return
	end
	for Ty = 0, BandTilesY - 1 do
		const TileY0 = (BandStartY + Ty * TILE_SIZE) :: number
		const TileH = math.min(TILE_SIZE, BandEndY - TileY0 + 1) :: number
		const TileY1 = (TileY0 + TileH - 1) :: number
		const TileFirstY = (TileY0 + bit32.band(TargetRem - TileY0, StepMask)) :: number
		const TileLastY = (TileY1 - bit32.band(TileY1 - TargetRem, StepMask)) :: number
		if
			TileFirstY > TileLastY
			or not QuadRendererHelper.HasBandOverlap(SpriteBuf, SpriteCount, TileFirstY, TileLastY, FieldPhase)
		then
			continue
		end
		const TileFieldH = (bit32.rshift(TileLastY - TileFirstY, StepShift) + 1) :: number
		const StripBytes = (TileFieldH * BandRowStride) :: number
		const ActiveStripZ = EnsureStripZBuf(StripBytes)
		buffer.fill(ActiveStripZ, 0, 0, StripBytes)
		QuadRendererHelper.RasterizeSpriteStrip(
			BandPixelBuf,
			bit32.rshift(TileFirstY - BandFirstY, StepShift) * BandRowStride,
			ActiveStripZ,
			ActiveWidth,
			TileFirstY,
			TileLastY,
			SpriteBuf,
			SpriteCount,
			TextureBuffers,
			TexW,
			FieldPhase
		)
	end
end

-- Functions --
-- ============================================================================
-- 1. ODD-ROW PACKING & DUAL-STREAM BAND RASTERIZATION
-- ============================================================================

--[=[
	Returns the number of rendered scanlines within `[StartY, EndY]` for all odd rows (`FieldPhase == nil`)
	or an interlaced field (`FieldPhase == 0` -> `Y % 4 == 1`, `FieldPhase == 1` -> `Y % 4 == 3`).
	@param StartY number -- Inclusive logical start scanline.
	@param EndY number -- Inclusive logical end scanline.
	@param FieldPhase number? -- Optional interlace field phase (`0` or `1`; `nil` counts all odd rows).
	@return number -- Packed row count.
]=]
function TileRasterizerMath.GetPackedRowCount(StartY: number, EndY: number, FieldPhase: number?): number
	if StartY > EndY or EndY < 1 then
		return 0
	end
	const StepShift = (if FieldPhase ~= nil then 2 else 1) :: number
	const StepMask = (if FieldPhase ~= nil then 3 else 1) :: number
	const TargetRem = (if FieldPhase == 1 then 3 else 1) :: number
	const StartClamped = (if StartY > 0 then StartY else 0) :: number
	const FirstY = (StartClamped + bit32.band(TargetRem - StartClamped, StepMask)) :: number
	const LastY = (EndY - bit32.band(EndY - TargetRem, StepMask)) :: number
	if FirstY > LastY then
		return 0
	end
	return bit32.rshift(LastY - FirstY, StepShift) + 1
end

--[=[
	Bins and rasterizes untextured and textured triangle streams across odd (or interlaced odd) scanlines
	in `[BandStartY, BandEndY]`, writing compact packed rows into `BandPixelBuf` (and optional `BandZBuf`).
	@param Input BandRenderInput -- Band geometry buffers, texture table, and output pixel/Z targets.
]=]
function TileRasterizerMath.RasterizeBandDual(Input: BandRenderInput)
	const BandStartY, BandEndY = Input.BandStartY, Input.BandEndY
	const ActiveWidth, ActiveHeight = Input.ActiveWidth, Input.ActiveHeight
	if BandStartY > BandEndY or ActiveWidth <= 0 or ActiveHeight <= 0 then return end

	const FieldPhase = Input.FieldPhase
	const StepShift = (if FieldPhase ~= nil then 2 else 1) :: number
	const StepMask = (if FieldPhase ~= nil then 3 else 1) :: number
	const TargetRem = (if FieldPhase == 1 then 3 else 1) :: number

	const BandPixelBuf, BandZBuf, BandInfoBuf = Input.BandPixelBuf, Input.BandZBuf, Input.BandInfoBuf
	const BandHeight = (BandEndY - BandStartY + 1) :: number
	const BandFirstY = (BandStartY + bit32.band(TargetRem - BandStartY, StepMask)) :: number
	const BandLastY = (BandEndY - bit32.band(BandEndY - TargetRem, StepMask)) :: number
	if BandFirstY > BandLastY then
		if BandInfoBuf then buffer.fill(BandInfoBuf, 0, 0, BandHeight * 4) end
		return
	end

	const SpriteBuf = Input.SpriteBuf
	const SpriteCount = (Input.SpriteCount or 0) :: number
	const InlineSprites = (
		BandZBuf == nil and SpriteCount > 0 and SpriteBuf ~= nil and buffer.len(SpriteBuf) >= QuadRendererHelper.SpriteStride
	) :: boolean
	const PackedBandHeight = (bit32.rshift(BandLastY - BandFirstY, StepShift) + 1) :: number
	const BandRowStride = (ActiveWidth * 4) :: number
	const BandByteLength = (PackedBandHeight * BandRowStride) :: number
	const TexW, TexH = Input.TextureWidth, Input.TextureHeight
	const BandTilesY = math.ceil(BandHeight / TILE_SIZE) :: number

	if Input.UntexBytes <= 0 and Input.TexBytes <= 0 then
		const EmptyStartClock = if BandInfoBuf ~= nil then os.clock() else 0 :: number
		buffer.fill(BandPixelBuf, 0, 0, BandByteLength)
		if BandZBuf then buffer.fill(BandZBuf, 0, 0, BandByteLength) end
		if BandInfoBuf then buffer.fill(BandInfoBuf, 0, 0, BandHeight * 4) end
		RasterizeEmptyBandSprites(
			BandPixelBuf, BandFirstY, BandRowStride, BandStartY, BandEndY, BandTilesY,
			ActiveWidth, TexW, Input.TextureBuffers, SpriteBuf, SpriteCount, InlineSprites,
			FieldPhase, StepShift, StepMask, TargetRem
		)
		if BandInfoBuf ~= nil then
			RasterInfoBuffer.CalibrateStripTiming(BandInfoBuf, 0, BandHeight, os.clock() - EmptyStartClock)
		end
		return
	end

	const TilesX = math.ceil(ActiveWidth / TILE_SIZE) :: number
	const TexWMask, TexHMask = TexW - 1, TexH - 1
	const TileHead = TileBinningHelper.ResetTileHeaders(TilesX * BandTilesY)

	const ActiveWorkDiff: buffer? = if BandInfoBuf ~= nil then BandWorkDiff else nil
	const BinStartClock = if BandInfoBuf ~= nil then os.clock() else 0 :: number
	if ActiveWorkDiff ~= nil then
		buffer.fill(ActiveWorkDiff, 0, 0, (BandHeight + 1) * 4)
	end

	local BinCursor = 0 :: number
	if Input.TexBytes > 0 then
		BinCursor = TileBinningHelper.BinTexturedReverse(
			Input.TexBuf, Input.TexBytes, TexW, TexH, TilesX, BandTilesY, BandStartY, BandEndY, ActiveWidth, BinCursor, ActiveWorkDiff, FieldPhase
		)
	end
	if Input.UntexBytes > 0 then
		BinCursor = TileBinningHelper.BinUntexturedReverse(
			Input.UntexBuf, Input.UntexBytes, TilesX, BandTilesY, BandStartY, BandEndY, ActiveWidth, BinCursor, ActiveWorkDiff, FieldPhase
		)
	end
	if BandInfoBuf ~= nil and ActiveWorkDiff ~= nil then
		RasterInfoBuffer.FinalizeBandDiff(ActiveWorkDiff, BandInfoBuf, BandHeight)
	end
	const BinShareSeconds = if BandInfoBuf ~= nil and BandTilesY > 0
		then (os.clock() - BinStartClock) / BandTilesY
		else 0 :: number
	if BinCursor <= 0 then
		buffer.fill(BandPixelBuf, 0, 0, BandByteLength)
		if BandZBuf then buffer.fill(BandZBuf, 0, 0, BandByteLength) end
		RasterizeEmptyBandSprites(
			BandPixelBuf, BandFirstY, BandRowStride, BandStartY, BandEndY, BandTilesY,
			ActiveWidth, TexW, Input.TextureBuffers, SpriteBuf, SpriteCount, InlineSprites,
			FieldPhase, StepShift, StepMask, TargetRem
		)
		if BandInfoBuf ~= nil then
			RasterInfoBuffer.CalibrateStripTiming(BandInfoBuf, 0, BandHeight, os.clock() - BinStartClock)
		end
		return
	end

	for Ty = 0, BandTilesY - 1 do
		const StripStartClock = if BandInfoBuf ~= nil then os.clock() else 0 :: number
		const TileY0 = (BandStartY + Ty * TILE_SIZE) :: number
		const TileH = math.min(TILE_SIZE, BandEndY - TileY0 + 1) :: number
		const TileY1 = (TileY0 + TileH - 1) :: number
		const TileFirstY = (TileY0 + bit32.band(TargetRem - TileY0, StepMask)) :: number
		const TileLastY = (TileY1 - bit32.band(TileY1 - TargetRem, StepMask)) :: number
		if TileFirstY > TileLastY then
			continue
		end
		const TileFieldH = (bit32.rshift(TileLastY - TileFirstY, StepShift) + 1) :: number
		const RowTileBase = (Ty * TilesX) :: number
		const BandStripOff = (bit32.rshift(TileFirstY - BandFirstY, StepShift) * BandRowStride) :: number
		const StripBytes = (TileFieldH * BandRowStride) :: number
		const StripSprites = (
			InlineSprites and SpriteBuf ~= nil and QuadRendererHelper.HasBandOverlap(SpriteBuf, SpriteCount, TileFirstY, TileLastY, FieldPhase)
		) :: boolean
		local ActiveZBuf: buffer? = BandZBuf
		local ZStripOff = BandStripOff :: number
		if StripSprites then
			ActiveZBuf = EnsureStripZBuf(StripBytes)
			ZStripOff = 0
		end
		const ExportZ = (ActiveZBuf ~= nil) :: boolean

		local RowAnyEntry = false :: boolean
		for CheckTx = 0, TilesX - 1 do
			if buffer.readi32(TileHead, (RowTileBase + CheckTx) * 4) >= 0 then RowAnyEntry = true; break end
		end
		if not RowAnyEntry then
			buffer.fill(BandPixelBuf, BandStripOff, 0, StripBytes)
			if ActiveZBuf then buffer.fill(ActiveZBuf, ZStripOff, 0, StripBytes) end
			if StripSprites and SpriteBuf ~= nil and ActiveZBuf ~= nil then
				QuadRendererHelper.RasterizeSpriteStrip(
					BandPixelBuf, BandStripOff, ActiveZBuf, ActiveWidth, TileFirstY, TileLastY,
					SpriteBuf, SpriteCount, Input.TextureBuffers, TexW, FieldPhase
				)
			end
			if BandInfoBuf ~= nil then
				RasterInfoBuffer.CalibrateStripTiming(
					BandInfoBuf, TileY0 - BandStartY, TileH, (os.clock() - StripStartClock) + BinShareSeconds
				)
			end
			continue
		end

		local Tx = 0 :: number
		while Tx < TilesX do
			const FirstEntry = buffer.readi32(TileHead, (RowTileBase + Tx) * 4) :: number
			if FirstEntry < 0 then
				const RunStartX = (Tx * TILE_SIZE) :: number
				local RunEndTx = (Tx + 1) :: number
				while RunEndTx < TilesX and buffer.readi32(TileHead, (RowTileBase + RunEndTx) * 4) < 0 do RunEndTx += 1 end
				const RunRowBytes = ((math.min(ActiveWidth, RunEndTx * TILE_SIZE) - RunStartX) * 4) :: number
				local DstOff = (BandStripOff + RunStartX * 4) :: number
				local ZOff = (ZStripOff + RunStartX * 4) :: number
				for _ = 0, TileFieldH - 1 do
					buffer.fill(BandPixelBuf, DstOff, 0, RunRowBytes)
					if ActiveZBuf then buffer.fill(ActiveZBuf, ZOff, 0, RunRowBytes); ZOff += BandRowStride end
					DstOff += BandRowStride
				end
				Tx = RunEndTx
				continue
			end

			const TileX0 = (Tx * TILE_SIZE) :: number
			const TileW = math.min(TILE_SIZE, ActiveWidth - TileX0) :: number
			const TileRowBytes = (TileW * 4) :: number
			const HasDrawnInTile, DirectWritten = TileEntryEvalHelper.RasterizeTileChain(
				FirstEntry, TileX0, TileY0, TileW, TileH,
				BandPixelBuf, BandStripOff, BandRowStride, ExportZ,
				Input.UntexBuf, Input.TexBuf, Input.TextureBuffers,
				TexW, TexH, TexWMask, TexHMask,
				TilePixelBuf, TileZBuf, FieldPhase
			)

			if DirectWritten then
				Tx += 1
				continue
			end

			local DstOff = (BandStripOff + TileX0 * 4) :: number
			local ZOff = (ZStripOff + TileX0 * 4) :: number
			if HasDrawnInTile then
				local SrcOff = 0 :: number
				for _ = 0, TileFieldH - 1 do
					buffer.copy(BandPixelBuf, DstOff, TilePixelBuf, SrcOff, TileRowBytes)
					if ActiveZBuf then buffer.copy(ActiveZBuf, ZOff, TileZBuf, SrcOff, TileRowBytes); ZOff += BandRowStride end
					SrcOff += TileRowBytes; DstOff += BandRowStride
				end
			else
				for _ = 0, TileFieldH - 1 do
					buffer.fill(BandPixelBuf, DstOff, 0, TileRowBytes)
					if ActiveZBuf then buffer.fill(ActiveZBuf, ZOff, 0, TileRowBytes); ZOff += BandRowStride end
					DstOff += BandRowStride
				end
			end
			Tx += 1
		end

		if StripSprites and SpriteBuf ~= nil and ActiveZBuf ~= nil then
			QuadRendererHelper.RasterizeSpriteStrip(
				BandPixelBuf, BandStripOff, ActiveZBuf, ActiveWidth, TileFirstY, TileLastY,
				SpriteBuf, SpriteCount, Input.TextureBuffers, TexW, FieldPhase
			)
		end
		if BandInfoBuf ~= nil then
			RasterInfoBuffer.CalibrateStripTiming(
				BandInfoBuf, TileY0 - BandStartY, TileH, (os.clock() - StripStartClock) + BinShareSeconds
			)
		end
	end
end

return TileRasterizerMath
