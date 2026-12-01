--!strict
--!native
--!optimize 2

-- Imports --
const TileEdgeHelper = require(script.Parent:WaitForChild("TileEdgeHelper"))
const TileTextureCache = require(script.Parent:WaitForChild("TileTextureCache"))
const TileTextureShader = require(script.Parent:WaitForChild("TileTextureShader"))

-- Settings --
const SPAN_FAR_CHUNK = TileTextureShader.SpanFarChunk :: number
const SMALL_INLINE_SHADE_PIXELS = 128 :: number

-- Variables --
local TileKernelHelper = {
	WriteSolidTileDirectToBand = TileEdgeHelper.WriteSolidTileDirectToBand,
	ComputeTileZMin = TileEdgeHelper.ComputeTileZMin,
}

-- Functions --

local function fillSolidNoZTest(
	TilePix: buffer, TileZ: buffer, StartOff: number, EndOff: number,
	PackedColor: number, ZStart: number, ZStepX: number, SkipZWrite: boolean
)
	local Off = StartOff :: number
	const UnrollLim = EndOff - 12 :: number
	if SkipZWrite then
		while Off <= UnrollLim do
			buffer.writeu32(TilePix, Off, PackedColor); buffer.writeu32(TilePix, Off + 4, PackedColor)
			buffer.writeu32(TilePix, Off + 8, PackedColor); buffer.writeu32(TilePix, Off + 12, PackedColor)
			Off += 16
		end
		while Off <= EndOff do
			buffer.writeu32(TilePix, Off, PackedColor); Off += 4
		end
		return
	end
	local CurZ = ZStart :: number
	while Off <= UnrollLim do
		buffer.writef32(TileZ, Off, CurZ); buffer.writeu32(TilePix, Off, PackedColor); CurZ += ZStepX
		buffer.writef32(TileZ, Off + 4, CurZ); buffer.writeu32(TilePix, Off + 4, PackedColor); CurZ += ZStepX
		buffer.writef32(TileZ, Off + 8, CurZ); buffer.writeu32(TilePix, Off + 8, PackedColor); CurZ += ZStepX
		buffer.writef32(TileZ, Off + 12, CurZ); buffer.writeu32(TilePix, Off + 12, PackedColor); CurZ += ZStepX
		Off += 16
	end
	while Off <= EndOff do
		buffer.writef32(TileZ, Off, CurZ); buffer.writeu32(TilePix, Off, PackedColor); CurZ += ZStepX; Off += 4
	end
end

--[=[
	Writes a single-entry `FullCover` textured tile directly into `BandPixelBuf` without touching `TilePixelBuf`.
]=]
function TileKernelHelper.WriteTexturedTileDirectToBand(
	BandPixelBuf: buffer, DstStartOff: number, BandRowStride: number, TileW: number, TileH: number,
	InvZOrigin: number, InvZStepX: number, InvZStepY: number,
	UOrigin: number, UStepX: number, UStepY: number, VOrigin: number, VStepX: number, VStepY: number,
	PackedColor: number, ActiveTex: buffer, TexW: number, TexH: number, TexWMask: number, TexHMask: number, DummyZBuf: buffer
)
	const TexRowBytes = TexW * 4 :: number
	const SafeMaxW, SafeMaxH = TexW - 1e-3, TexH - 1e-3
	const ShadedTex = TileTextureCache.GetShadedTexture(ActiveTex, PackedColor, TexW, TexH)
	if
		TileTextureShader.RasterizeFullCoverBilinear(
			TileW, TileH, InvZOrigin, InvZStepX, InvZStepY, UOrigin, UStepX, UStepY, VOrigin, VStepX, VStepY,
			ShadedTex, TexRowBytes, SafeMaxW, SafeMaxH, TexWMask, TexHMask, true, true, BandPixelBuf, DummyZBuf, DstStartOff, BandRowStride
		)
	then
		return
	end

	const AbsZStepFar, EndDelta = math.abs(InvZStepX * SPAN_FAR_CHUNK), (TileW - 1) * 4
	local RowInvZ, RowU, RowV, DstRowOff = InvZOrigin, UOrigin, VOrigin, DstStartOff
	for _ = 0, TileH - 1 do
		TileTextureShader.DrawSpanPreShadedFast(
			DstRowOff, DstRowOff + EndDelta, RowInvZ, RowU, RowV, InvZStepX, UStepX, VStepX,
			ShadedTex, TexRowBytes, SafeMaxW, SafeMaxH, TexWMask, TexHMask, AbsZStepFar, true, true, BandPixelBuf, DummyZBuf, 0
		)
		RowInvZ += InvZStepY; RowU += UStepY; RowV += VStepY; DstRowOff += BandRowStride
	end
end

--[=[
	Rasterizes an untextured triangle over `[TileW x TileH]` with hoisted Z-test/Z-write fast paths.
]=]
function TileKernelHelper.RasterizeUntexturedTileImpl(
	TileW: number, TileH: number, FullCover: boolean, SkipZTest: boolean, SkipZWrite: boolean,
	E0: number, E1: number, E2: number, E0SX: number, E1SX: number, E2SX: number, E0SY: number, E1SY: number, E2SY: number,
	ZOrigin: number, InvZStepX: number, ZStepY: number,
	RowMinIn: number?, RowMaxIn: number?, ColMinIn: number?, ColMaxIn: number?,
	PackedColor: number, TilePix: buffer, TileZ: buffer
)
	const TileRowStride, MaxOffsetX = TileW * 4, TileW - 1
	if FullCover then
		if SkipZTest and SkipZWrite then
			fillSolidNoZTest(TilePix, TileZ, 0, TileH * TileRowStride - 4, PackedColor, 0, 0, true)
			return
		end
		local RowInvZ, RowOffset = ZOrigin, 0
		if SkipZTest then
			for _ = 0, TileH - 1 do
				fillSolidNoZTest(TilePix, TileZ, RowOffset, RowOffset + MaxOffsetX * 4, PackedColor, RowInvZ, InvZStepX, false)
				RowInvZ += ZStepY; RowOffset += TileRowStride
			end
			return
		end
		for _ = 0, TileH - 1 do
			local CurZ = RowInvZ :: number
			for Off = RowOffset, RowOffset + MaxOffsetX * 4, 4 do
				if CurZ > buffer.readf32(TileZ, Off) then
					if not SkipZWrite then buffer.writef32(TileZ, Off, CurZ) end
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
		RowStart, RowEnd = TileEdgeHelper.ClampHorizontalRowBounds(E0, E1, E2, E0SX, E1SX, E2SX, E0SY, E1SY, E2SY, RowStart, RowEnd)
		if RowStart > RowEnd then return end
	end

	local LX0, LStep0, LX1, LStep1, RX0, RStep0, RX1, RStep1 =
		TileEdgeHelper.ComputePartialEdgeSteppers(E0, E1, E2, E0SX, E1SX, E2SX, E0SY, E1SY, E2SY, RowStart, ColMin, ColMax)
	local RowOffset, RowInvZ = RowStart * TileRowStride, ZOrigin + RowStart * ZStepY

	for _ = RowStart, RowEnd do
		const SpanS = math.max(ColMin, math.ceil(if LX0 > LX1 then LX0 else LX1)) :: number
		const SpanE = math.min(ColMax, math.floor(if RX0 < RX1 then RX0 else RX1)) :: number
		if SpanS <= SpanE then
			if SkipZTest then
				fillSolidNoZTest(TilePix, TileZ, RowOffset + SpanS * 4, RowOffset + SpanE * 4, PackedColor, RowInvZ + SpanS * InvZStepX, InvZStepX, SkipZWrite)
			else
				local CurZ = RowInvZ + SpanS * InvZStepX :: number
				for Off = RowOffset + SpanS * 4, RowOffset + SpanE * 4, 4 do
					if CurZ > buffer.readf32(TileZ, Off) then
						if not SkipZWrite then buffer.writef32(TileZ, Off, CurZ) end
						buffer.writeu32(TilePix, Off, PackedColor)
					end
					CurZ += InvZStepX
				end
			end
		end
		LX0 += LStep0; LX1 += LStep1; RX0 += RStep0; RX1 += RStep1
		RowInvZ += ZStepY; RowOffset += TileRowStride
	end
end

--[=[
	Rasterizes a perspective-textured triangle over `[TileW x TileH]`.
]=]
function TileKernelHelper.RasterizeTexturedTileImpl(
	TileW: number, TileH: number, FullCover: boolean, SkipZTest: boolean, SkipZWrite: boolean,
	E0: number, E1: number, E2: number, E0SX: number, E1SX: number, E2SX: number, E0SY: number, E1SY: number, E2SY: number,
	InvZOrigin: number, InvZStepX: number, InvZStepY: number, UOrigin: number, UStepX: number, UStepY: number, VOrigin: number, VStepX: number, VStepY: number,
	RowMinIn: number?, RowMaxIn: number?, ColMinIn: number?, ColMaxIn: number?,
	PackedColor: number, ActiveTex: buffer, TexW: number, TexH: number, TexWMask: number, TexHMask: number,
	TilePix: buffer, TileZ: buffer
)
	const TileRowBytes, DxMax, TexRowBytes = TileW * 4, TileW - 1, TexW * 4
	const SafeMaxW, SafeMaxH, AbsZStepFar = TexW - 1e-3, TexH - 1e-3, math.abs(InvZStepX * SPAN_FAR_CHUNK)

	if FullCover then
		const ShadedTex = TileTextureCache.GetShadedTexture(ActiveTex, PackedColor, TexW, TexH)
		if
			TileTextureShader.RasterizeFullCoverBilinear(
				TileW, TileH, InvZOrigin, InvZStepX, InvZStepY, UOrigin, UStepX, UStepY, VOrigin, VStepX, VStepY,
				ShadedTex, TexRowBytes, SafeMaxW, SafeMaxH, TexWMask, TexHMask, SkipZTest, SkipZWrite, TilePix, TileZ
			)
		then
			return
		end
		local RowInvZ, RowU, RowV, TileRowOff = InvZOrigin, UOrigin, VOrigin, 0
		const EndDelta = DxMax * 4 :: number
		for _ = 0, TileH - 1 do
			TileTextureShader.DrawSpanPreShadedFast(
				TileRowOff, TileRowOff + EndDelta, RowInvZ, RowU, RowV, InvZStepX, UStepX, VStepX,
				ShadedTex, TexRowBytes, SafeMaxW, SafeMaxH, TexWMask, TexHMask, AbsZStepFar, SkipZTest, SkipZWrite, TilePix, TileZ
			)
			RowInvZ += InvZStepY; RowU += UStepY; RowV += VStepY; TileRowOff += TileRowBytes
		end
		return
	end

	local RowStart = if RowMinIn ~= nil then RowMinIn else 0 :: number
	local RowEnd = if RowMaxIn ~= nil then RowMaxIn else (TileH - 1) :: number
	const ColMin = if ColMinIn ~= nil then ColMinIn else 0 :: number
	const ColMax = if ColMaxIn ~= nil then ColMaxIn else DxMax :: number
	if RowMinIn == nil then
		RowStart, RowEnd = TileEdgeHelper.ClampHorizontalRowBounds(E0, E1, E2, E0SX, E1SX, E2SX, E0SY, E1SY, E2SY, RowStart, RowEnd)
		if RowStart > RowEnd then return end
	end

	local LX0, LStep0, LX1, LStep1, RX0, RStep0, RX1, RStep1 =
		TileEdgeHelper.ComputePartialEdgeSteppers(E0, E1, E2, E0SX, E1SX, E2SX, E0SY, E1SY, E2SY, RowStart, ColMin, ColMax)
	local TileRowOff, RowInvZ, RowU, RowV =
		RowStart * TileRowBytes, InvZOrigin + RowStart * InvZStepY, UOrigin + RowStart * UStepY, VOrigin + RowStart * VStepY

	const CachedHit = TileTextureCache.FindCached(ActiveTex, bit32.band(PackedColor, 0x00FFFFFF), TexW * TexH * 4)
	if CachedHit == nil and (RowEnd - RowStart + 1) * (ColMax - ColMin + 1) <= SMALL_INLINE_SHADE_PIXELS then
		const SR, SG, SB = bit32.band(PackedColor, 0xFF), bit32.band(bit32.rshift(PackedColor, 8), 0xFF), bit32.band(bit32.rshift(PackedColor, 16), 0xFF)
		if SR == SG and SG == SB then
			const ShadeMul = if SR > 0 then SR + 1 else 0 :: number
			for _ = RowStart, RowEnd do
				const SpanS = math.max(ColMin, math.ceil(if LX0 > LX1 then LX0 else LX1)) :: number
				const SpanE = math.min(ColMax, math.floor(if RX0 < RX1 then RX0 else RX1)) :: number
				if SpanS <= SpanE then
					TileTextureShader.DrawSpanInlineGrayShade(
						TileRowOff + SpanS * 4, TileRowOff + SpanE * 4, RowInvZ + SpanS * InvZStepX, RowU + SpanS * UStepX, RowV + SpanS * VStepX,
						InvZStepX, UStepX, VStepX, ActiveTex, ShadeMul, TexRowBytes, TexWMask, TexHMask, AbsZStepFar, SkipZTest, SkipZWrite, TilePix, TileZ
					)
				end
				LX0 += LStep0; LX1 += LStep1; RX0 += RStep0; RX1 += RStep1
				RowInvZ += InvZStepY; RowU += UStepY; RowV += VStepY; TileRowOff += TileRowBytes
			end
			return
		end
	end

	const ShadedTex = CachedHit or TileTextureCache.GetShadedTexture(ActiveTex, PackedColor, TexW, TexH)
	for _ = RowStart, RowEnd do
		const SpanS = math.max(ColMin, math.ceil(if LX0 > LX1 then LX0 else LX1)) :: number
		const SpanE = math.min(ColMax, math.floor(if RX0 < RX1 then RX0 else RX1)) :: number
		if SpanS <= SpanE then
			TileTextureShader.DrawSpanPreShadedFast(
				TileRowOff + SpanS * 4, TileRowOff + SpanE * 4, RowInvZ + SpanS * InvZStepX, RowU + SpanS * UStepX, RowV + SpanS * VStepX,
				InvZStepX, UStepX, VStepX, ShadedTex, TexRowBytes, SafeMaxW, SafeMaxH, TexWMask, TexHMask, AbsZStepFar, SkipZTest, SkipZWrite, TilePix, TileZ
			)
		end
		LX0 += LStep0; LX1 += LStep1; RX0 += RStep0; RX1 += RStep1
		RowInvZ += InvZStepY; RowU += UStepY; RowV += VStepY; TileRowOff += TileRowBytes
	end
end

return TileKernelHelper
