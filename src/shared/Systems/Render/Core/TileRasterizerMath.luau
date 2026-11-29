--!strict
--!native
--!optimize 2

--[=[
	@class TileRasterizerMath
	Cache-resident `32x32` tile software rasterizer preserving `VirtualEngine`'s
	transparent sky clear (`PACKED_CLEAR_COLOR = 0`) and optional Z-buffer export.
]=]

const RenderConfig = require(script.Parent.Parent.Parent.Parent:WaitForChild("Configs"):WaitForChild("RenderConfig"))
const BufferHelper = require(script.Parent:WaitForChild("BufferHelper"))
const TileTextureCache = require(script.Parent:WaitForChild("TileTextureCache"))
const TileTextureShader = require(script.Parent:WaitForChild("TileTextureShader"))
const TileBinningHelper = require(script.Parent:WaitForChild("TileBinningHelper"))
const TileKernelHelper = require(script.Parent:WaitForChild("TileKernelHelper"))
const TileEntryEvalHelper = require(script.Parent:WaitForChild("TileEntryEvalHelper"))

const TILE_SIZE = (RenderConfig.RasterTileSize or 32) :: number
const UNTEXTURED_STRIDE = (RenderConfig.UntexturedBufferLayoutSize or 32) :: number
const TEXTURED_STRIDE = (RenderConfig.RenderBufferLayoutSize or 64) :: number
const PACKED_CLEAR_COLOR = 0 :: number

const TileHead = TileBinningHelper.TileHead

export type SpanDrawInput = TileTextureShader.SpanDrawInput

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

export type TileTriInput = {
	TileW: number, TileH: number,
	FullCover: boolean, SkipZTest: boolean, SkipZWrite: boolean,
	E0: number, E1: number, E2: number,
	E0StepX: number, E1StepX: number, E2StepX: number,
	E0StepY: number, E1StepY: number, E2StepY: number,
	SInvZ0: number, SInvZ1: number, SInvZ2: number,
	InvZOrigin: number, InvZStepX: number, InvZStepY: number,
	RowMin: number?, RowMax: number?, ColMin: number?, ColMax: number?,
	PackedColor: number, TilePixelBuf: buffer, TileZBuf: buffer,
	SU0: number?, SV0: number?, SU1: number?, SV1: number?, SU2: number?, SV2: number?,
	ActiveTex: buffer?, TexWidth: number?, TexWMask: number?, TexHMask: number?,
}

const TilePixelBuf = buffer.create(TILE_SIZE * TILE_SIZE * 4) :: buffer
const TileZBuf = buffer.create(TILE_SIZE * TILE_SIZE * 4) :: buffer
const TileClearTemplate = buffer.create(TILE_SIZE * TILE_SIZE * 4) :: buffer
for ClearIdx = 0, TILE_SIZE * TILE_SIZE * 4 - 4, 4 do
	buffer.writeu32(TileClearTemplate, ClearIdx, PACKED_CLEAR_COLOR)
end

local TileRasterizerMath = {
	TileSize = TILE_SIZE,
	UntexturedStride = UNTEXTURED_STRIDE,
	TexturedStride = TEXTURED_STRIDE,
	GetShadedTexture = TileTextureCache.GetShadedTexture,
	DrawPreShadedSpan = TileTextureShader.DrawPreShadedSpan,
}

function TileRasterizerMath.RasterizeUntexturedTile(Tri: TileTriInput)
	TileKernelHelper.RasterizeUntexturedTileImpl(
		Tri.TileW, Tri.TileH, Tri.FullCover, Tri.SkipZTest, Tri.SkipZWrite,
		Tri.E0, Tri.E1, Tri.E2, Tri.E0StepX, Tri.E1StepX, Tri.E2StepX, Tri.E0StepY, Tri.E1StepY, Tri.E2StepY,
		Tri.InvZOrigin, Tri.InvZStepX, Tri.InvZStepY, Tri.RowMin, Tri.RowMax, Tri.ColMin, Tri.ColMax,
		Tri.PackedColor, Tri.TilePixelBuf, Tri.TileZBuf
	)
end

function TileRasterizerMath.RasterizeTexturedTile(Tri: TileTriInput)
	const TexW, TexWMask, TexHMask = Tri.TexWidth :: number, Tri.TexWMask :: number, Tri.TexHMask :: number
	const SU0, SV0, SU1, SV1, SU2, SV2 =
		Tri.SU0 :: number, Tri.SV0 :: number, Tri.SU1 :: number, Tri.SV1 :: number, Tri.SU2 :: number, Tri.SV2 :: number
	const E0SX, E1SX, E2SX = Tri.E0StepX, Tri.E1StepX, Tri.E2StepX
	const E0SY, E1SY, E2SY = Tri.E0StepY, Tri.E1StepY, Tri.E2StepY
	const E0, E1, E2 = Tri.E0, Tri.E1, Tri.E2
	TileKernelHelper.RasterizeTexturedTileImpl(
		Tri.TileW, Tri.TileH, Tri.FullCover, Tri.SkipZTest, Tri.SkipZWrite,
		E0, E1, E2, E0SX, E1SX, E2SX, E0SY, E1SY, E2SY,
		Tri.InvZOrigin, Tri.InvZStepX, Tri.InvZStepY,
		E0 * SU0 + E1 * SU1 + E2 * SU2, E0SX * SU0 + E1SX * SU1 + E2SX * SU2, E0SY * SU0 + E1SY * SU1 + E2SY * SU2,
		E0 * SV0 + E1 * SV1 + E2 * SV2, E0SX * SV0 + E1SX * SV1 + E2SX * SV2, E0SY * SV0 + E1SY * SV1 + E2SY * SV2,
		Tri.RowMin, Tri.RowMax, Tri.ColMin, Tri.ColMax,
		Tri.PackedColor, Tri.ActiveTex :: buffer, TexW, TexHMask + 1, TexWMask, TexHMask, Tri.TilePixelBuf, Tri.TileZBuf
	)
end

function TileRasterizerMath.RasterizeBandDual(Input: BandRenderInput)
	const BandStartY, BandEndY = Input.BandStartY, Input.BandEndY
	const ActiveWidth, ActiveHeight = Input.ActiveWidth, Input.ActiveHeight
	if BandStartY > BandEndY or ActiveWidth <= 0 or ActiveHeight <= 0 then return end

	const BandPixelBuf, BandZBuf = Input.BandPixelBuf, Input.BandZBuf
	const ExportZ = (BandZBuf ~= nil) :: boolean
	const BandHeight = BandEndY - BandStartY + 1 :: number
	const BandRowStride = ActiveWidth * 4 :: number
	const BandByteLength = BandHeight * BandRowStride :: number

	if Input.UntexBytes <= 0 and Input.TexBytes <= 0 then
		buffer.copy(BandPixelBuf, 0, BufferHelper.EnsureClearTemplate(BandByteLength), 0, BandByteLength)
		if BandZBuf then buffer.fill(BandZBuf, 0, 0, BandByteLength) end
		return
	end

	const TilesX = math.ceil(ActiveWidth / TILE_SIZE) :: number
	const BandTilesY = math.ceil(BandHeight / TILE_SIZE) :: number
	const TexW, TexH = Input.TextureWidth, Input.TextureHeight
	const TexWMask, TexHMask = TexW - 1, TexH - 1
	buffer.fill(TileHead, 0, 0xFF, TilesX * BandTilesY * 4)

	local BinCursor = 0 :: number
	if Input.TexBytes > 0 then
		BinCursor = TileBinningHelper.BinTexturedReverse(Input.TexBuf, Input.TexBytes, TexW, TexH, TilesX, BandTilesY, BandStartY, BandEndY, ActiveWidth, BinCursor)
	end
	if Input.UntexBytes > 0 then
		BinCursor = TileBinningHelper.BinUntexturedReverse(Input.UntexBuf, Input.UntexBytes, TilesX, BandTilesY, BandStartY, BandEndY, ActiveWidth, BinCursor)
	end
	if BinCursor <= 0 then
		buffer.copy(BandPixelBuf, 0, BufferHelper.EnsureClearTemplate(BandByteLength), 0, BandByteLength)
		if BandZBuf then buffer.fill(BandZBuf, 0, 0, BandByteLength) end
		return
	end

	const ClearStripTemplate = BufferHelper.EnsureClearTemplate(TILE_SIZE * BandRowStride)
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
			buffer.copy(BandPixelBuf, BandStripOff, ClearStripTemplate, 0, StripBytes)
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
					buffer.copy(BandPixelBuf, DstOff, ClearStripTemplate, 0, RunRowBytes)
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
				TilePixelBuf, TileZBuf, TileClearTemplate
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
						buffer.copy(BandPixelBuf, DstOff, TileClearTemplate, 0, TileRowBytes)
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
