--!strict
--!native
--!optimize 2

--[=[
	@class TileTextureShader
	Perspective-correct `8x8` / `12` / `24`-pixel affine UV sub-span and full-cover
	bilinear tile shaders for `TileRasterizerMath`.
]=]

const RenderConfig = require(script.Parent.Parent.Parent.Parent:WaitForChild("Configs"):WaitForChild("RenderConfig"))

const SPAN_FAR_CHUNK = (RenderConfig.SpanFarSubdivisionPixels or 24) :: number
const SPAN_NEAR_CHUNK = (RenderConfig.SpanNearSubdivisionPixels or 12) :: number
const SPAN_SLOPE_THRESHOLD = (RenderConfig.SpanPerspectiveSlopeThreshold or 0.22) :: number
const INV_SPAN_FAR_CHUNK, INV_SPAN_NEAR_CHUNK = (1 / SPAN_FAR_CHUNK), (1 / SPAN_NEAR_CHUNK)
const MAX_SPAN_CHUNK = math.max(SPAN_FAR_CHUNK, SPAN_NEAR_CHUNK) :: number

export type SpanDrawInput = {
	StartOffset: number, EndOffset: number,
	StartInvZ: number, StartUOverZ: number, StartVOverZ: number,
	InvZStepX: number, UOverZStepX: number, VOverZStepX: number,
	ShadedTex: buffer, TexW: number, TexH: number, TexWMask: number, TexHMask: number,
	SkipZTest: boolean, SkipZWrite: boolean, PixelBuf: buffer, ZBuf: buffer,
}

const InvStepsBuf = buffer.create((MAX_SPAN_CHUNK + 1) * 8) :: buffer
for StepCount = 1, MAX_SPAN_CHUNK do
	buffer.writef64(InvStepsBuf, StepCount * 8, 1 / StepCount)
end

local TileTextureShader = { SpanFarChunk = SPAN_FAR_CHUNK }

function TileTextureShader.DrawSpanPreShadedFast(
	StartOffset: number, EndOffset: number,
	StartInvZ: number, StartUOverZ: number, StartVOverZ: number,
	InvZStepX: number, UOverZStepX: number, VOverZStepX: number,
	ShadedTex: buffer, TexRowBytes: number, SafeMaxW: number, SafeMaxH: number,
	TexWMask: number, TexHMask: number, AbsZStepFar: number,
	SkipZTest: boolean, SkipZWrite: boolean, PixelBuf: buffer, ZBuf: buffer
)
	local BufferOffset = StartOffset :: number
	local CurInvZ, CurUOverZ, CurVOverZ = StartInvZ, StartUOverZ, StartVOverZ
	const DepthStart = 1 / CurInvZ :: number
	local CurU, CurV = CurUOverZ * DepthStart, CurVOverZ * DepthStart

	while BufferOffset <= EndOffset do
		const Remaining = ((EndOffset - BufferOffset) // 4) + 1 :: number
		const MaxChunk = if AbsZStepFar > SPAN_SLOPE_THRESHOLD * math.abs(CurInvZ) then SPAN_NEAR_CHUNK else SPAN_FAR_CHUNK :: number
		const IsInterior = Remaining > MaxChunk :: boolean
		const Chunk = if IsInterior then MaxChunk else Remaining :: number
		local StepU, StepV, NextInvZ, NextUOverZ, NextVOverZ = 0, 0, CurInvZ, CurUOverZ, CurVOverZ
		local NextU, NextV, LastU, LastV = CurU, CurV, CurU, CurV

		if IsInterior then
			NextInvZ, NextUOverZ, NextVOverZ = CurInvZ + Chunk * InvZStepX, CurUOverZ + Chunk * UOverZStepX, CurVOverZ + Chunk * VOverZStepX
			const DepthEnd = 1 / NextInvZ :: number
			NextU, NextV = NextUOverZ * DepthEnd, NextVOverZ * DepthEnd
			const InvChunk = if Chunk == SPAN_FAR_CHUNK then INV_SPAN_FAR_CHUNK else INV_SPAN_NEAR_CHUNK :: number
			StepU, StepV, LastU, LastV = (NextU - CurU) * InvChunk, (NextV - CurV) * InvChunk, NextU, NextV
		elseif Chunk > 1 then
			const EndSteps = Chunk - 1 :: number
			const EndDepth = 1 / (CurInvZ + EndSteps * InvZStepX) :: number
			const EndU, EndV = (CurUOverZ + EndSteps * UOverZStepX) * EndDepth, (CurVOverZ + EndSteps * VOverZStepX) * EndDepth
			const InvSteps = buffer.readf64(InvStepsBuf, EndSteps * 8) :: number
			StepU, StepV, LastU, LastV = (EndU - CurU) * InvSteps, (EndV - CurV) * InvSteps, EndU, EndV
		end

		const InBounds = (CurU >= 1e-3 and LastU >= 1e-3 and CurU <= SafeMaxW and LastU <= SafeMaxW and CurV >= 1e-3 and LastV >= 1e-3 and CurV <= SafeMaxH and LastV <= SafeMaxH) :: boolean
		const ChunkEndOffset = BufferOffset + (Chunk - 1) * 4 :: number

		if SkipZTest and SkipZWrite and InBounds then
			local PxOff = BufferOffset :: number
			const UnrollLim = ChunkEndOffset - 12 :: number
			while PxOff <= UnrollLim do
				buffer.writeu32(PixelBuf, PxOff, buffer.readu32(ShadedTex, math.floor(CurV) * TexRowBytes + math.floor(CurU) * 4)); CurU += StepU; CurV += StepV
				buffer.writeu32(PixelBuf, PxOff + 4, buffer.readu32(ShadedTex, math.floor(CurV) * TexRowBytes + math.floor(CurU) * 4)); CurU += StepU; CurV += StepV
				buffer.writeu32(PixelBuf, PxOff + 8, buffer.readu32(ShadedTex, math.floor(CurV) * TexRowBytes + math.floor(CurU) * 4)); CurU += StepU; CurV += StepV
				buffer.writeu32(PixelBuf, PxOff + 12, buffer.readu32(ShadedTex, math.floor(CurV) * TexRowBytes + math.floor(CurU) * 4)); CurU += StepU; CurV += StepV
				PxOff += 16
			end
			while PxOff <= ChunkEndOffset do
				buffer.writeu32(PixelBuf, PxOff, buffer.readu32(ShadedTex, math.floor(CurV) * TexRowBytes + math.floor(CurU) * 4))
				CurU += StepU; CurV += StepV; PxOff += 4
			end
		elseif SkipZTest then
			for PxOff = BufferOffset, ChunkEndOffset, 4 do
				if not SkipZWrite then buffer.writef32(ZBuf, PxOff, CurInvZ) end
				const TX = if InBounds then math.floor(CurU) else math.clamp(math.floor(CurU), 0, TexWMask) :: number
				const TY = if InBounds then math.floor(CurV) else math.clamp(math.floor(CurV), 0, TexHMask) :: number
				buffer.writeu32(PixelBuf, PxOff, buffer.readu32(ShadedTex, TY * TexRowBytes + TX * 4))
				CurInvZ += InvZStepX; CurU += StepU; CurV += StepV
			end
		else
			for PxOff = BufferOffset, ChunkEndOffset, 4 do
				if CurInvZ > buffer.readf32(ZBuf, PxOff) then
					if not SkipZWrite then buffer.writef32(ZBuf, PxOff, CurInvZ) end
					const TX = if InBounds then math.floor(CurU) else math.clamp(math.floor(CurU), 0, TexWMask) :: number
					const TY = if InBounds then math.floor(CurV) else math.clamp(math.floor(CurV), 0, TexHMask) :: number
					buffer.writeu32(PixelBuf, PxOff, buffer.readu32(ShadedTex, TY * TexRowBytes + TX * 4))
				end
				CurInvZ += InvZStepX; CurU += StepU; CurV += StepV
			end
		end

		BufferOffset = ChunkEndOffset + 4
		if IsInterior then CurInvZ, CurUOverZ, CurVOverZ, CurU, CurV = NextInvZ, NextUOverZ, NextVOverZ, NextU, NextV end
	end
end

function TileTextureShader.DrawSpanInlineGrayShade(
	StartOffset: number, EndOffset: number,
	StartInvZ: number, StartUOverZ: number, StartVOverZ: number,
	InvZStepX: number, UOverZStepX: number, VOverZStepX: number,
	RawTex: buffer, ShadeMul: number, TexRowBytes: number,
	TexWMask: number, TexHMask: number, AbsZStepFar: number,
	SkipZTest: boolean, SkipZWrite: boolean, PixelBuf: buffer, ZBuf: buffer
)
	local BufferOffset = StartOffset :: number
	local CurInvZ, CurUOverZ, CurVOverZ = StartInvZ, StartUOverZ, StartVOverZ
	const DepthStart = 1 / CurInvZ :: number
	local CurU, CurV = CurUOverZ * DepthStart, CurVOverZ * DepthStart
	const IsFullbright = (ShadeMul >= 256) :: boolean

	while BufferOffset <= EndOffset do
		const Remaining = ((EndOffset - BufferOffset) // 4) + 1 :: number
		const MaxChunk = if AbsZStepFar > SPAN_SLOPE_THRESHOLD * math.abs(CurInvZ) then SPAN_NEAR_CHUNK else SPAN_FAR_CHUNK :: number
		const IsInterior = Remaining > MaxChunk :: boolean
		const Chunk = if IsInterior then MaxChunk else Remaining :: number
		local StepU, StepV, NextInvZ, NextUOverZ, NextVOverZ, NextU, NextV = 0, 0, CurInvZ, CurUOverZ, CurVOverZ, CurU, CurV
		if IsInterior then
			NextInvZ, NextUOverZ, NextVOverZ = CurInvZ + Chunk * InvZStepX, CurUOverZ + Chunk * UOverZStepX, CurVOverZ + Chunk * VOverZStepX
			const DepthEnd = 1 / NextInvZ :: number
			NextU, NextV = NextUOverZ * DepthEnd, NextVOverZ * DepthEnd
			const InvChunk = if Chunk == SPAN_FAR_CHUNK then INV_SPAN_FAR_CHUNK else INV_SPAN_NEAR_CHUNK :: number
			StepU, StepV = (NextU - CurU) * InvChunk, (NextV - CurV) * InvChunk
		elseif Chunk > 1 then
			const EndSteps = Chunk - 1 :: number
			const EndDepth, InvSteps = 1 / (CurInvZ + EndSteps * InvZStepX), buffer.readf64(InvStepsBuf, EndSteps * 8)
			StepU = ((CurUOverZ + EndSteps * UOverZStepX) * EndDepth - CurU) * InvSteps
			StepV = ((CurVOverZ + EndSteps * VOverZStepX) * EndDepth - CurV) * InvSteps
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
		if IsInterior then CurInvZ, CurUOverZ, CurVOverZ, CurU, CurV = NextInvZ, NextUOverZ, NextVOverZ, NextU, NextV end
	end
end

function TileTextureShader.RasterizeFullCoverBilinear(
	TileW: number, TileH: number,
	InvZOrigin: number, InvZStepX: number, InvZStepY: number,
	UOrigin: number, UStepX: number, UStepY: number,
	VOrigin: number, VStepX: number, VStepY: number,
	ShadedTex: buffer, TexRowBytes: number, SafeMaxW: number, SafeMaxH: number,
	TexWMask: number, TexHMask: number,
	SkipZTest: boolean, SkipZWrite: boolean, TilePix: buffer, TileZ: buffer
): boolean
	const DxMax, DyMax = TileW - 1, TileH - 1
	if DxMax <= 0 or DyMax <= 0 then return false end
	const IZTL, IZTR = InvZOrigin, InvZOrigin + DxMax * InvZStepX
	const IZBL = InvZOrigin + DyMax * InvZStepY :: number
	const IZBR = IZBL + DxMax * InvZStepX :: number
	const MinIZ = math.min(IZTL, IZTR, IZBL, IZBR) :: number
	if MinIZ <= 1e-6 or (math.abs(InvZStepX * DxMax) + math.abs(InvZStepY * DyMax)) > SPAN_SLOPE_THRESHOLD * MinIZ then
		return false
	end

	const DTL, DTR, DBL, DBR = 1 / IZTL, 1 / IZTR, 1 / IZBL, 1 / IZBR
	const UTL, VTL, UTR, VTR = UOrigin * DTL, VOrigin * DTL, (UOrigin + DxMax * UStepX) * DTR, (VOrigin + DxMax * VStepX) * DTR
	const UBL, VBL, UBR, VBR = (UOrigin + DyMax * UStepY) * DBL, (VOrigin + DyMax * VStepY) * DBL, (UOrigin + DxMax * UStepX + DyMax * UStepY) * DBR, (VOrigin + DxMax * VStepX + DyMax * VStepY) * DBR
	const AllInBounds = (math.min(UTL, UTR, UBL, UBR) >= 1e-3 and math.max(UTL, UTR, UBL, UBR) <= SafeMaxW and math.min(VTL, VTR, VBL, VBR) >= 1e-3 and math.max(VTL, VTR, VBL, VBR) <= SafeMaxH) :: boolean
	const InvDx, InvDy, TileRowBytes, EndDelta = 1 / DxMax, 1 / DyMax, TileW * 4, DxMax * 4
	const LUStepY, LVStepY, RUStepY, RVStepY = (UBL - UTL) * InvDy, (VBL - VTL) * InvDy, (UBR - UTR) * InvDy, (VBR - VTR) * InvDy
	local LU, LV, RU, RV, RowInvZ, TileRowOff = UTL, VTL, UTR, VTR, InvZOrigin, 0

	if SkipZTest and SkipZWrite and AllInBounds then
		for _ = 0, DyMax do
			local CurU, CurV, PxOff = LU, LV, TileRowOff
			const StepU, StepV, RowEnd = (RU - LU) * InvDx, (RV - LV) * InvDx, TileRowOff + EndDelta
			while PxOff <= RowEnd - 12 do
				buffer.writeu32(TilePix, PxOff, buffer.readu32(ShadedTex, math.floor(CurV) * TexRowBytes + math.floor(CurU) * 4)); CurU += StepU; CurV += StepV
				buffer.writeu32(TilePix, PxOff + 4, buffer.readu32(ShadedTex, math.floor(CurV) * TexRowBytes + math.floor(CurU) * 4)); CurU += StepU; CurV += StepV
				buffer.writeu32(TilePix, PxOff + 8, buffer.readu32(ShadedTex, math.floor(CurV) * TexRowBytes + math.floor(CurU) * 4)); CurU += StepU; CurV += StepV
				buffer.writeu32(TilePix, PxOff + 12, buffer.readu32(ShadedTex, math.floor(CurV) * TexRowBytes + math.floor(CurU) * 4)); CurU += StepU; CurV += StepV
				PxOff += 16
			end
			while PxOff <= RowEnd do
				buffer.writeu32(TilePix, PxOff, buffer.readu32(ShadedTex, math.floor(CurV) * TexRowBytes + math.floor(CurU) * 4))
				CurU += StepU; CurV += StepV; PxOff += 4
			end
			LU += LUStepY; LV += LVStepY; RU += RUStepY; RV += RVStepY; TileRowOff += TileRowBytes
		end
		return true
	end

	for _ = 0, DyMax do
		local CurZ, CurU, CurV = RowInvZ, LU, LV
		const StepU, StepV = (RU - LU) * InvDx, (RV - LV) * InvDx
		for PxOff = TileRowOff, TileRowOff + EndDelta, 4 do
			if SkipZTest or CurZ > buffer.readf32(TileZ, PxOff) then
				if not SkipZWrite then buffer.writef32(TileZ, PxOff, CurZ) end
				const TX = if AllInBounds then math.floor(CurU) else math.clamp(math.floor(CurU), 0, TexWMask) :: number
				const TY = if AllInBounds then math.floor(CurV) else math.clamp(math.floor(CurV), 0, TexHMask) :: number
				buffer.writeu32(TilePix, PxOff, buffer.readu32(ShadedTex, TY * TexRowBytes + TX * 4))
			end
			CurZ += InvZStepX; CurU += StepU; CurV += StepV
		end
		LU += LUStepY; LV += LVStepY; RU += RUStepY; RV += RVStepY; RowInvZ += InvZStepY; TileRowOff += TileRowBytes
	end
	return true
end

function TileTextureShader.DrawPreShadedSpan(Span: SpanDrawInput)
	const TexW, TexH = Span.TexW, Span.TexH
	TileTextureShader.DrawSpanPreShadedFast(
		Span.StartOffset, Span.EndOffset, Span.StartInvZ, Span.StartUOverZ, Span.StartVOverZ,
		Span.InvZStepX, Span.UOverZStepX, Span.VOverZStepX,
		Span.ShadedTex, TexW * 4, TexW - 1e-3, TexH - 1e-3,
		Span.TexWMask, Span.TexHMask, math.abs(Span.InvZStepX * SPAN_FAR_CHUNK),
		Span.SkipZTest, Span.SkipZWrite, Span.PixelBuf, Span.ZBuf
	)
end

return TileTextureShader
