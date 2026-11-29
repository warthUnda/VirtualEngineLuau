--!strict
--!native
--!optimize 2

--[=[
	@class TileKernelHelper
	L1-resident untextured and textured tile rasterization kernels.
]=]

const TileEdgeHelper = require(script.Parent:WaitForChild("TileEdgeHelper"))
const TileTextureCache = require(script.Parent:WaitForChild("TileTextureCache"))
const TileTextureShader = require(script.Parent:WaitForChild("TileTextureShader"))

const SPAN_FAR_CHUNK = TileTextureShader.SpanFarChunk :: number
const SMALL_INLINE_SHADE_PIXELS = 128 :: number

local TileKernelHelper = {
	WriteSolidTileDirectToBand = TileEdgeHelper.WriteSolidTileDirectToBand,
	ComputeTileZMin = TileEdgeHelper.ComputeTileZMin,
}

function TileKernelHelper.RasterizeUntexturedTileImpl(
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
	local RowOffset = RowStart * TileRowStride :: number
	local RowInvZ = ZOrigin + RowStart * ZStepY :: number

	for _ = RowStart, RowEnd do
		const SpanS = math.max(ColMin, math.ceil(if LX0 > LX1 then LX0 else LX1)) :: number
		const SpanE = math.min(ColMax, math.floor(if RX0 < RX1 then RX0 else RX1)) :: number
		if SpanS <= SpanE then
			local CurZ = RowInvZ + SpanS * InvZStepX :: number
			for Off = RowOffset + SpanS * 4, RowOffset + SpanE * 4, 4 do
				if SkipZTest or CurZ > buffer.readf32(TileZ, Off) then
					if not SkipZWrite then buffer.writef32(TileZ, Off, CurZ) end
					buffer.writeu32(TilePix, Off, PackedColor)
				end
				CurZ += InvZStepX
			end
		end
		LX0 += LStep0; LX1 += LStep1; RX0 += RStep0; RX1 += RStep1
		RowInvZ += ZStepY; RowOffset += TileRowStride
	end
end

function TileKernelHelper.RasterizeTexturedTileImpl(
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
		const ShadedTex = TileTextureCache.GetShadedTexture(ActiveTex, PackedColor, TexW, TexH)
		if
			TileTextureShader.RasterizeFullCoverBilinear(
				TileW, TileH, InvZOrigin, InvZStepX, InvZStepY,
				UOrigin, UStepX, UStepY, VOrigin, VStepX, VStepY,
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
			TileTextureShader.DrawSpanPreShadedFast(
				TileRowOff, TileRowOff + EndDelta, RowInvZ, RowU, RowV,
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
		RowStart, RowEnd = TileEdgeHelper.ClampHorizontalRowBounds(E0, E1, E2, E0SX, E1SX, E2SX, E0SY, E1SY, E2SY, RowStart, RowEnd)
		if RowStart > RowEnd then return end
	end

	local LX0, LStep0, LX1, LStep1, RX0, RStep0, RX1, RStep1 =
		TileEdgeHelper.ComputePartialEdgeSteppers(E0, E1, E2, E0SX, E1SX, E2SX, E0SY, E1SY, E2SY, RowStart, ColMin, ColMax)
	local TileRowOff = RowStart * TileRowBytes :: number
	local RowInvZ = InvZOrigin + RowStart * InvZStepY :: number
	local RowU = UOrigin + RowStart * UStepY :: number
	local RowV = VOrigin + RowStart * VStepY :: number

	const CachedHit = TileTextureCache.FindCached(ActiveTex, bit32.band(PackedColor, 0x00FFFFFF), TexW * TexH * 4)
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
					TileTextureShader.DrawSpanInlineGrayShade(
						TileRowOff + SpanS * 4, TileRowOff + SpanE * 4,
						RowInvZ + SpanS * InvZStepX, RowU + SpanS * UStepX, RowV + SpanS * VStepX,
						InvZStepX, UStepX, VStepX, ActiveTex, ShadeMul, TexRowBytes, TexWMask, TexHMask, AbsZStepFar,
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

	const ShadedTex = CachedHit or TileTextureCache.GetShadedTexture(ActiveTex, PackedColor, TexW, TexH)
	for _ = RowStart, RowEnd do
		const SpanS = math.max(ColMin, math.ceil(if LX0 > LX1 then LX0 else LX1)) :: number
		const SpanE = math.min(ColMax, math.floor(if RX0 < RX1 then RX0 else RX1)) :: number
		if SpanS <= SpanE then
			TileTextureShader.DrawSpanPreShadedFast(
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

return TileKernelHelper
