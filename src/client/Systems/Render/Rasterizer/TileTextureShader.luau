--!strict
--!optimize 2

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Libraries --
const RenderConfig = require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Configs"):WaitForChild("RenderConfig"))

-- Settings --
const SPAN_FAR_CHUNK = RenderConfig.SpanFarSubdivisionPixels :: number
const SPAN_NEAR_CHUNK = RenderConfig.SpanNearSubdivisionPixels :: number
const SPAN_SLOPE_THRESHOLD = RenderConfig.SpanPerspectiveSlopeThreshold :: number
const INV_SPAN_FAR_CHUNK, INV_SPAN_NEAR_CHUNK = (1 / SPAN_FAR_CHUNK), (1 / SPAN_NEAR_CHUNK)
const MAX_SPAN_CHUNK = math.max(SPAN_FAR_CHUNK, SPAN_NEAR_CHUNK) :: number
const AFFINE_Z_REL_EPS = 1e-5 :: number

-- Variables --
const InvStepsBuf = buffer.create((MAX_SPAN_CHUNK + 1) * 8) :: buffer
for StepCount = 1, MAX_SPAN_CHUNK do
	buffer.writef64(InvStepsBuf, StepCount * 8, 1 / StepCount)
end

local TileTextureShader = { SpanFarChunk = SPAN_FAR_CHUNK }

-- Functions --

local function fillInBoundsUnrolled(
	PixelBuf: buffer, ZBuf: buffer, StartOff: number, EndOff: number, ZStartOff: number,
	ShadedTex: buffer, TexRowBytes: number, UIn: number, VIn: number, StepU: number, StepV: number,
	ZIn: number, ZStepX: number, SkipZWrite: boolean
): (number, number, number)
	local CurU, CurV, CurZ, PxOff = UIn, VIn, ZIn, StartOff
	const UnrollLim = EndOff - 12 :: number
	if SkipZWrite then
		while PxOff <= UnrollLim do
			buffer.writeu32(PixelBuf, PxOff, buffer.readu32(ShadedTex, math.floor(CurV) * TexRowBytes + math.floor(CurU) * 4)); CurU += StepU; CurV += StepV
			buffer.writeu32(PixelBuf, PxOff + 4, buffer.readu32(ShadedTex, math.floor(CurV) * TexRowBytes + math.floor(CurU) * 4)); CurU += StepU; CurV += StepV
			buffer.writeu32(PixelBuf, PxOff + 8, buffer.readu32(ShadedTex, math.floor(CurV) * TexRowBytes + math.floor(CurU) * 4)); CurU += StepU; CurV += StepV
			buffer.writeu32(PixelBuf, PxOff + 12, buffer.readu32(ShadedTex, math.floor(CurV) * TexRowBytes + math.floor(CurU) * 4)); CurU += StepU; CurV += StepV
			PxOff += 16
		end
		while PxOff <= EndOff do
			buffer.writeu32(PixelBuf, PxOff, buffer.readu32(ShadedTex, math.floor(CurV) * TexRowBytes + math.floor(CurU) * 4))
			CurU += StepU; CurV += StepV; PxOff += 4
		end
		return CurU, CurV, CurZ
	end

	local ZOff = ZStartOff :: number
	while PxOff <= UnrollLim do
		buffer.writef32(ZBuf, ZOff, CurZ); buffer.writeu32(PixelBuf, PxOff, buffer.readu32(ShadedTex, math.floor(CurV) * TexRowBytes + math.floor(CurU) * 4)); CurZ += ZStepX; CurU += StepU; CurV += StepV
		buffer.writef32(ZBuf, ZOff + 4, CurZ); buffer.writeu32(PixelBuf, PxOff + 4, buffer.readu32(ShadedTex, math.floor(CurV) * TexRowBytes + math.floor(CurU) * 4)); CurZ += ZStepX; CurU += StepU; CurV += StepV
		buffer.writef32(ZBuf, ZOff + 8, CurZ); buffer.writeu32(PixelBuf, PxOff + 8, buffer.readu32(ShadedTex, math.floor(CurV) * TexRowBytes + math.floor(CurU) * 4)); CurZ += ZStepX; CurU += StepU; CurV += StepV
		buffer.writef32(ZBuf, ZOff + 12, CurZ); buffer.writeu32(PixelBuf, PxOff + 12, buffer.readu32(ShadedTex, math.floor(CurV) * TexRowBytes + math.floor(CurU) * 4)); CurZ += ZStepX; CurU += StepU; CurV += StepV
		PxOff += 16; ZOff += 16
	end
	while PxOff <= EndOff do
		buffer.writef32(ZBuf, ZOff, CurZ); buffer.writeu32(PixelBuf, PxOff, buffer.readu32(ShadedTex, math.floor(CurV) * TexRowBytes + math.floor(CurU) * 4))
		CurZ += ZStepX; CurU += StepU; CurV += StepV; PxOff += 4; ZOff += 4
	end
	return CurU, CurV, CurZ
end

--[=[
	Draws a perspective-subdivided span from a pre-shaded texture with hoisted Z/bounds fast paths.
]=]
function TileTextureShader.DrawSpanPreShadedFast(
	StartOffset: number, EndOffset: number, StartInvZ: number, StartUOverZ: number, StartVOverZ: number,
	InvZStepX: number, UOverZStepX: number, VOverZStepX: number,
	ShadedTex: buffer, TexRowBytes: number, SafeMaxW: number, SafeMaxH: number,
	TexWMask: number, TexHMask: number, AbsZStepFar: number,
	SkipZTest: boolean, SkipZWrite: boolean, PixelBuf: buffer, ZBuf: buffer, ZStartOffsetIn: number?
)
	local BufferOffset = StartOffset :: number
	local ZOffset = if ZStartOffsetIn ~= nil then ZStartOffsetIn else StartOffset :: number
	local CurInvZ, CurUOverZ, CurVOverZ = StartInvZ, StartUOverZ, StartVOverZ
	const DepthStart = 1 / CurInvZ :: number
	local CurU, CurV = CurUOverZ * DepthStart, CurVOverZ * DepthStart
	const TotalSteps = (EndOffset - StartOffset) // 4 :: number

	if TotalSteps <= 0 or math.abs(InvZStepX * TotalSteps) <= AFFINE_Z_REL_EPS * math.abs(CurInvZ) then
		const StepU, StepV = UOverZStepX * DepthStart, VOverZStepX * DepthStart
		const LastU, LastV = CurU + StepU * TotalSteps, CurV + StepV * TotalSteps
		if SkipZTest and CurU >= 1e-3 and LastU >= 1e-3 and CurU <= SafeMaxW and LastU <= SafeMaxW and CurV >= 1e-3 and LastV >= 1e-3 and CurV <= SafeMaxH and LastV <= SafeMaxH then
			fillInBoundsUnrolled(PixelBuf, ZBuf, StartOffset, EndOffset, ZOffset, ShadedTex, TexRowBytes, CurU, CurV, StepU, StepV, CurInvZ, InvZStepX, SkipZWrite)
			return
		end
	end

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
		const ChunkBytes = (Chunk - 1) * 4 :: number
		const ChunkEndOffset = BufferOffset + ChunkBytes :: number

		if SkipZTest and InBounds then
			CurU, CurV, CurInvZ = fillInBoundsUnrolled(
				PixelBuf, ZBuf, BufferOffset, ChunkEndOffset, ZOffset, ShadedTex, TexRowBytes, CurU, CurV, StepU, StepV, CurInvZ, InvZStepX, SkipZWrite
			)
		elseif SkipZTest then
			local ZOff = ZOffset :: number
			for PxOff = BufferOffset, ChunkEndOffset, 4 do
				if not SkipZWrite then buffer.writef32(ZBuf, ZOff, CurInvZ) end
				buffer.writeu32(PixelBuf, PxOff, buffer.readu32(ShadedTex, math.clamp(math.floor(CurV), 0, TexHMask) * TexRowBytes + math.clamp(math.floor(CurU), 0, TexWMask) * 4))
				CurInvZ += InvZStepX; CurU += StepU; CurV += StepV; ZOff += 4
			end
		elseif InBounds then
			local ZOff = ZOffset :: number
			for PxOff = BufferOffset, ChunkEndOffset, 4 do
				if CurInvZ > buffer.readf32(ZBuf, ZOff) then
					if not SkipZWrite then buffer.writef32(ZBuf, ZOff, CurInvZ) end
					buffer.writeu32(PixelBuf, PxOff, buffer.readu32(ShadedTex, math.floor(CurV) * TexRowBytes + math.floor(CurU) * 4))
				end
				CurInvZ += InvZStepX; CurU += StepU; CurV += StepV; ZOff += 4
			end
		else
			local ZOff = ZOffset :: number
			for PxOff = BufferOffset, ChunkEndOffset, 4 do
				if CurInvZ > buffer.readf32(ZBuf, ZOff) then
					if not SkipZWrite then buffer.writef32(ZBuf, ZOff, CurInvZ) end
					buffer.writeu32(PixelBuf, PxOff, buffer.readu32(ShadedTex, math.clamp(math.floor(CurV), 0, TexHMask) * TexRowBytes + math.clamp(math.floor(CurU), 0, TexWMask) * 4))
				end
				CurInvZ += InvZStepX; CurU += StepU; CurV += StepV; ZOff += 4
			end
		end

		BufferOffset = ChunkEndOffset + 4
		ZOffset += ChunkBytes + 4
		if IsInterior then
			CurInvZ, CurUOverZ, CurVOverZ, CurU, CurV = NextInvZ, NextUOverZ, NextVOverZ, NextU, NextV
		end
	end
end

--[=[
	Draws a small grayscale-shaded textured span inline without populating `TileTextureCache`.
]=]
function TileTextureShader.DrawSpanInlineGrayShade(
	StartOffset: number, EndOffset: number, StartInvZ: number, StartUOverZ: number, StartVOverZ: number,
	InvZStepX: number, UOverZStepX: number, VOverZStepX: number,
	RawTex: buffer, ShadeMul: number, TexRowBytes: number, TexWMask: number, TexHMask: number, AbsZStepFar: number,
	SkipZTest: boolean, SkipZWrite: boolean, PixelBuf: buffer, ZBuf: buffer
)
	local BufferOffset, CurInvZ, CurUOverZ, CurVOverZ = StartOffset, StartInvZ, StartUOverZ, StartVOverZ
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
			StepU, StepV = ((CurUOverZ + EndSteps * UOverZStepX) * EndDepth - CurU) * InvSteps, ((CurVOverZ + EndSteps * VOverZStepX) * EndDepth - CurV) * InvSteps
		end

		const ChunkEndOffset = BufferOffset + (Chunk - 1) * 4 :: number
		for PxOff = BufferOffset, ChunkEndOffset, 4 do
			if SkipZTest or CurInvZ > buffer.readf32(ZBuf, PxOff) then
				if not SkipZWrite then buffer.writef32(ZBuf, PxOff, CurInvZ) end
				const TexCol = buffer.readu32(RawTex, math.clamp(math.floor(CurV), 0, TexHMask) * TexRowBytes + math.clamp(math.floor(CurU), 0, TexWMask) * 4) :: number
				if IsFullbright then
					buffer.writeu32(PixelBuf, PxOff, bit32.bor(TexCol, 0xFF000000))
				else
					buffer.writeu32(
						PixelBuf, PxOff,
						bit32.bor(
							bit32.band(bit32.rshift(bit32.band(TexCol, 0x00FF00FF) * ShadeMul, 8), 0x00FF00FF),
							bit32.band(bit32.rshift(bit32.band(TexCol, 0x0000FF00) * ShadeMul, 8), 0x0000FF00),
							0xFF000000
						)
					)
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

--[=[
	Rasterizes a shallow-perspective `FullCover` tile using 4 corner `1/Z` divides into `DstPix` (scratch or direct band).
]=]
function TileTextureShader.RasterizeFullCoverBilinear(
	TileW: number, TileH: number, InvZOrigin: number, InvZStepX: number, InvZStepY: number,
	UOrigin: number, UStepX: number, UStepY: number, VOrigin: number, VStepX: number, VStepY: number,
	ShadedTex: buffer, TexRowBytes: number, SafeMaxW: number, SafeMaxH: number, TexWMask: number, TexHMask: number,
	SkipZTest: boolean, SkipZWrite: boolean, DstPix: buffer, TileZ: buffer,
	DstStartOffIn: number?, DstRowStrideIn: number?
): boolean
	const DxMax, DyMax = TileW - 1, TileH - 1
	if DxMax <= 0 or DyMax <= 0 then
		return false
	end
	const IZTL, IZTR = InvZOrigin, InvZOrigin + DxMax * InvZStepX
	const IZBL = InvZOrigin + DyMax * InvZStepY :: number
	const IZBR = IZBL + DxMax * InvZStepX :: number
	const MinIZ = math.min(IZTL, IZTR, IZBL, IZBR) :: number
	if MinIZ <= 1e-6 or (math.abs(InvZStepX * DxMax) + math.abs(InvZStepY * DyMax)) > SPAN_SLOPE_THRESHOLD * MinIZ then
		return false
	end

	const DTL, DTR, DBL, DBR = 1 / IZTL, 1 / IZTR, 1 / IZBL, 1 / IZBR
	const UTL, VTL, UTR, VTR = UOrigin * DTL, VOrigin * DTL, (UOrigin + DxMax * UStepX) * DTR, (VOrigin + DxMax * VStepX) * DTR
	const UBL, VBL = (UOrigin + DyMax * UStepY) * DBL, (VOrigin + DyMax * VStepY) * DBL
	const UBR, VBR = (UOrigin + DxMax * UStepX + DyMax * UStepY) * DBR, (VOrigin + DxMax * VStepX + DyMax * VStepY) * DBR
	const AllInBounds = (math.min(UTL, UTR, UBL, UBR) >= 1e-3 and math.max(UTL, UTR, UBL, UBR) <= SafeMaxW and math.min(VTL, VTR, VBL, VBR) >= 1e-3 and math.max(VTL, VTR, VBL, VBR) <= SafeMaxH) :: boolean

	const InvDx, InvDy, EndDelta, TileRowBytes = 1 / DxMax, 1 / DyMax, DxMax * 4, TileW * 4
	const DstRowStride = if DstRowStrideIn ~= nil then DstRowStrideIn else TileRowBytes :: number
	const LUStepY, LVStepY, RUStepY, RVStepY = (UBL - UTL) * InvDy, (VBL - VTL) * InvDy, (UBR - UTR) * InvDy, (VBR - VTR) * InvDy
	local LU, LV, RU, RV, RowInvZ, ZRowOff = UTL, VTL, UTR, VTR, InvZOrigin, 0
	local DstRowOff = if DstStartOffIn ~= nil then DstStartOffIn else 0 :: number

	if SkipZTest and AllInBounds then
		for _ = 0, DyMax do
			fillInBoundsUnrolled(
				DstPix, TileZ, DstRowOff, DstRowOff + EndDelta, ZRowOff, ShadedTex, TexRowBytes,
				LU, LV, (RU - LU) * InvDx, (RV - LV) * InvDx, RowInvZ, InvZStepX, SkipZWrite
			)
			LU += LUStepY; LV += LVStepY; RU += RUStepY; RV += RVStepY
			RowInvZ += InvZStepY; DstRowOff += DstRowStride; ZRowOff += TileRowBytes
		end
		return true
	end

	for _ = 0, DyMax do
		local CurZ, CurU, CurV, ZOff = RowInvZ, LU, LV, ZRowOff
		const StepU, StepV = (RU - LU) * InvDx, (RV - LV) * InvDx
		for PxOff = DstRowOff, DstRowOff + EndDelta, 4 do
			if SkipZTest or CurZ > buffer.readf32(TileZ, ZOff) then
				if not SkipZWrite then buffer.writef32(TileZ, ZOff, CurZ) end
				const TX = if AllInBounds then math.floor(CurU) else math.clamp(math.floor(CurU), 0, TexWMask) :: number
				const TY = if AllInBounds then math.floor(CurV) else math.clamp(math.floor(CurV), 0, TexHMask) :: number
				buffer.writeu32(DstPix, PxOff, buffer.readu32(ShadedTex, TY * TexRowBytes + TX * 4))
			end
			CurZ += InvZStepX; CurU += StepU; CurV += StepV; ZOff += 4
		end
		LU += LUStepY; LV += LVStepY; RU += RUStepY; RV += RVStepY
		RowInvZ += InvZStepY; DstRowOff += DstRowStride; ZRowOff += TileRowBytes
	end
	return true
end

return TileTextureShader
