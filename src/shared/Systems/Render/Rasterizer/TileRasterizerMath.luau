--!strict
--!native
--!optimize 2

--[=[
	@class TileRasterizerMath
	Cache-resident `32x32` tile software rasterizer preserving `VirtualEngine`'s
	transparent sky clear (`0`) and optional Z-buffer export.
]=]

-- Libraries --
const RenderConfig = require(script.Parent.Parent.Parent.Parent:WaitForChild("Configs"):WaitForChild("RenderConfig"))
const TileBinningHelper = require(script.Parent:WaitForChild("TileBinningHelper"))
const TileEntryEvalHelper = require(script.Parent:WaitForChild("TileEntryEvalHelper"))
const RasterInfoBuffer = require(script.Parent:WaitForChild("RasterInfoBuffer"))

-- Configs --
const TILE_SIZE = RenderConfig.RasterTileSize :: number
const MAX_HEIGHT = RenderConfig.RenderHeight :: number
const UNTEXTURED_STRIDE = RenderConfig.UntexturedBufferLayoutSize :: number
const TEXTURED_STRIDE = RenderConfig.RenderBufferLayoutSize :: number
const TileHead = TileBinningHelper.TileHead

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
}

-- Buffers
const TilePixelBuf = buffer.create(TILE_SIZE * TILE_SIZE * 4) :: buffer
const TileZBuf = buffer.create(TILE_SIZE * TILE_SIZE * 4) :: buffer
const BandWorkDiff = buffer.create((MAX_HEIGHT + 1) * 4) :: buffer

-- Tables --
local TileRasterizerMath = {
	TileSize = TILE_SIZE,
	UntexturedStride = UNTEXTURED_STRIDE,
	TexturedStride = TEXTURED_STRIDE,
}

-- Functions --
-- ============================================================================
-- 1. DUAL-STREAM BAND RASTERIZATION
-- ============================================================================

--[=[
	Bins and rasterizes untextured and textured triangle streams across a horizontal Y-band.
	@param Input BandRenderInput -- Band geometry buffers, texture table, and output pixel/Z targets.
]=]
function TileRasterizerMath.RasterizeBandDual(Input: BandRenderInput)
	const BandStartY, BandEndY = Input.BandStartY, Input.BandEndY
	const ActiveWidth, ActiveHeight = Input.ActiveWidth, Input.ActiveHeight
	if BandStartY > BandEndY or ActiveWidth <= 0 or ActiveHeight <= 0 then return end

	const BandPixelBuf, BandZBuf, BandInfoBuf = Input.BandPixelBuf, Input.BandZBuf, Input.BandInfoBuf
	const ExportZ = (BandZBuf ~= nil) :: boolean
	const BandHeight = BandEndY - BandStartY + 1 :: number
	const BandRowStride = ActiveWidth * 4 :: number
	const BandByteLength = BandHeight * BandRowStride :: number

	if Input.UntexBytes <= 0 and Input.TexBytes <= 0 then
		buffer.fill(BandPixelBuf, 0, 0, BandByteLength)
		if BandZBuf then buffer.fill(BandZBuf, 0, 0, BandByteLength) end
		if BandInfoBuf then buffer.fill(BandInfoBuf, 0, 0, BandHeight * 4) end
		return
	end

	const TilesX = math.ceil(ActiveWidth / TILE_SIZE) :: number
	const BandTilesY = math.ceil(BandHeight / TILE_SIZE) :: number
	const TexW, TexH = Input.TextureWidth, Input.TextureHeight
	const TexWMask, TexHMask = TexW - 1, TexH - 1
	buffer.fill(TileHead, 0, 0xFF, TilesX * BandTilesY * 4)

	const ActiveWorkDiff: buffer? = if BandInfoBuf ~= nil then BandWorkDiff else nil
	if ActiveWorkDiff ~= nil then
		buffer.fill(ActiveWorkDiff, 0, 0, (BandHeight + 1) * 4)
	end

	local BinCursor = 0 :: number
	if Input.TexBytes > 0 then
		BinCursor = TileBinningHelper.BinTexturedReverse(
			Input.TexBuf, Input.TexBytes, TexW, TexH, TilesX, BandTilesY, BandStartY, BandEndY, ActiveWidth, BinCursor, ActiveWorkDiff
		)
	end
	if Input.UntexBytes > 0 then
		BinCursor = TileBinningHelper.BinUntexturedReverse(
			Input.UntexBuf, Input.UntexBytes, TilesX, BandTilesY, BandStartY, BandEndY, ActiveWidth, BinCursor, ActiveWorkDiff
		)
	end
	if BandInfoBuf ~= nil and ActiveWorkDiff ~= nil then
		RasterInfoBuffer.FinalizeBandDiff(ActiveWorkDiff, BandInfoBuf, BandHeight)
	end
	if BinCursor <= 0 then
		buffer.fill(BandPixelBuf, 0, 0, BandByteLength)
		if BandZBuf then buffer.fill(BandZBuf, 0, 0, BandByteLength) end
		return
	end

	for Ty = 0, BandTilesY - 1 do
		const TileY0 = BandStartY + Ty * TILE_SIZE :: number
		const TileH = math.min(TILE_SIZE, BandEndY - TileY0 + 1) :: number
		const RowTileBase = Ty * TilesX :: number
		const BandStripOff = (TileY0 - BandStartY) * BandRowStride :: number

		local RowAnyEntry = false :: boolean
		for CheckTx = 0, TilesX - 1 do
			if buffer.readi32(TileHead, (RowTileBase + CheckTx) * 4) >= 0 then RowAnyEntry = true; break end
		end
		if not RowAnyEntry then
			const StripBytes = TileH * BandRowStride :: number
			buffer.fill(BandPixelBuf, BandStripOff, 0, StripBytes)
			if BandZBuf then buffer.fill(BandZBuf, BandStripOff, 0, StripBytes) end
			continue
		end

		local Tx = 0 :: number
		while Tx < TilesX do
			const FirstEntry = buffer.readi32(TileHead, (RowTileBase + Tx) * 4) :: number
			if FirstEntry < 0 then
				const RunStartX = Tx * TILE_SIZE :: number
				local RunEndTx = Tx + 1 :: number
				while RunEndTx < TilesX and buffer.readi32(TileHead, (RowTileBase + RunEndTx) * 4) < 0 do RunEndTx += 1 end
				const RunRowBytes = (math.min(ActiveWidth, RunEndTx * TILE_SIZE) - RunStartX) * 4 :: number
				local DstOff = BandStripOff + RunStartX * 4 :: number
				for _ = 0, TileH - 1 do
					buffer.fill(BandPixelBuf, DstOff, 0, RunRowBytes)
					if BandZBuf then buffer.fill(BandZBuf, DstOff, 0, RunRowBytes) end
					DstOff += BandRowStride
				end
				Tx = RunEndTx
				continue
			end

			const TileX0 = Tx * TILE_SIZE :: number
			const TileW = math.min(TILE_SIZE, ActiveWidth - TileX0) :: number
			const TileRowBytes = TileW * 4 :: number
			const HasDrawnInTile, DirectWritten = TileEntryEvalHelper.RasterizeTileChain(
				FirstEntry, TileX0, TileY0, TileW, TileH,
				BandPixelBuf, BandStripOff, BandRowStride, ExportZ,
				Input.UntexBuf, Input.TexBuf, Input.TextureBuffers,
				TexW, TexH, TexWMask, TexHMask,
				TilePixelBuf, TileZBuf
			)

			if not DirectWritten then
				local DstOff = BandStripOff + TileX0 * 4 :: number
				if HasDrawnInTile then
					local SrcOff = 0 :: number
					for _ = 0, TileH - 1 do
						buffer.copy(BandPixelBuf, DstOff, TilePixelBuf, SrcOff, TileRowBytes)
						if BandZBuf then buffer.copy(BandZBuf, DstOff, TileZBuf, SrcOff, TileRowBytes) end
						SrcOff += TileRowBytes; DstOff += BandRowStride
					end
				else
					for _ = 0, TileH - 1 do
						buffer.fill(BandPixelBuf, DstOff, 0, TileRowBytes)
						if BandZBuf then buffer.fill(BandZBuf, DstOff, 0, TileRowBytes) end
						DstOff += BandRowStride
					end
				end
			end
			Tx += 1
		end
	end
end

return TileRasterizerMath
