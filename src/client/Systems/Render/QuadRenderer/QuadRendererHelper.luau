--!strict
--!optimize 2

--[=[
	@class QuadRendererHelper
	Stateless sprite record serializer, band-overlap tester, and odd-scanline
	billboard sprite strip rasterizer.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const ConfigsFolder = ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Configs")

-- Libraries --
const RenderConfig = require(ConfigsFolder:WaitForChild("RenderConfig"))

-- Configs --
const SPRITE_STRIDE = RenderConfig.SpriteQuadStride :: number
const FLAG_FLIP_X = 1 :: number
const FLAG_HAS_TINT = 2 :: number

-- Tables --
local QuadRendererHelper = {
	SpriteStride = SPRITE_STRIDE,
	FlagFlipX = FLAG_FLIP_X,
	FlagHasTint = FLAG_HAS_TINT,
}

-- Functions --
-- ============================================================================
-- 1. SPRITE STAGING & BAND RASTERIZATION
-- ============================================================================

--[=[
	Writes one `48B` projected sprite quad record into `OutBuf` at `SpriteIndex`.
	@param OutBuf buffer -- Destination sprite staging buffer.
	@param SpriteIndex number -- 0-based sprite record slot.
	@param InvZ number -- Reciprocal camera-space depth (`1 / Z`).
	@param MinX number -- Clamped inclusive screen min X.
	@param MaxX number -- Clamped inclusive screen max X.
	@param MinY number -- Clamped inclusive odd start scanline.
	@param MaxY number -- Clamped inclusive odd end scanline.
	@param QuadLeft number -- Unclamped projected left edge X.
	@param QuadTop number -- Unclamped projected top edge Y.
	@param InvQuadW number -- Reciprocal screen quad width (`1 / QuadW`).
	@param InvQuadH number -- Reciprocal screen quad height (`1 / QuadH`).
	@param TextureId number -- Numeric `TextureTable` identifier.
	@param AlphaCutoff number -- Alpha cutout threshold (`0..255`).
	@param FlipX boolean -- Whether to mirror horizontal UVs.
	@param TintR number -- Red tint multiplier (`0..1`).
	@param TintG number -- Green tint multiplier (`0..1`).
	@param TintB number -- Blue tint multiplier (`0..1`).
]=]
function QuadRendererHelper.WriteSpriteRecord(
	OutBuf: buffer,
	SpriteIndex: number,
	InvZ: number,
	MinX: number, MaxX: number,
	MinY: number, MaxY: number,
	QuadLeft: number, QuadTop: number,
	InvQuadW: number, InvQuadH: number,
	TextureId: number,
	AlphaCutoff: number,
	FlipX: boolean,
	TintR: number, TintG: number, TintB: number
)
	const Off = SpriteIndex * SPRITE_STRIDE :: number
	const HasTint = (TintR < 0.999 or TintG < 0.999 or TintB < 0.999) :: boolean
	const Flags = (if FlipX then FLAG_FLIP_X else 0) + (if HasTint then FLAG_HAS_TINT else 0) :: number

	buffer.writef32(OutBuf, Off, InvZ)
	buffer.writei16(OutBuf, Off + 4, MinX)
	buffer.writei16(OutBuf, Off + 6, MaxX)
	buffer.writei16(OutBuf, Off + 8, MinY)
	buffer.writei16(OutBuf, Off + 10, MaxY)
	buffer.writef32(OutBuf, Off + 12, QuadLeft)
	buffer.writef32(OutBuf, Off + 16, QuadTop)
	buffer.writef32(OutBuf, Off + 20, InvQuadW)
	buffer.writef32(OutBuf, Off + 24, InvQuadH)
	buffer.writeu16(OutBuf, Off + 28, TextureId)
	buffer.writeu8(OutBuf, Off + 30, math.clamp(math.floor(AlphaCutoff), 0, 255))
	buffer.writeu8(OutBuf, Off + 31, Flags)
	buffer.writef32(OutBuf, Off + 32, TintR)
	buffer.writef32(OutBuf, Off + 36, TintG)
	buffer.writef32(OutBuf, Off + 40, TintB)
	buffer.writeu32(OutBuf, Off + 44, 0)
end

--[=[
	Returns whether any staged sprite in `[0 .. SpriteCount - 1]` overlaps an odd scanline in `[BandStartY, BandEndY]`.
	@param SpriteBuf buffer -- Packed billboard sprite record slice.
	@param SpriteCount number -- Number of staged sprite records.
	@param BandStartY number -- Inclusive band start scanline.
	@param BandEndY number -- Inclusive band end scanline.
	@param FieldPhase number? -- Optional interlace field phase (`0` or `1`; `nil` checks all odd rows).
	@return boolean -- True when at least one sprite touches an odd scanline in the band.
]=]
function QuadRendererHelper.HasBandOverlap(
	SpriteBuf: buffer,
	SpriteCount: number,
	BandStartY: number,
	BandEndY: number,
	FieldPhase: number?
): boolean
	if SpriteCount <= 0 or BandStartY > BandEndY or BandEndY < 1 then
		return false
	end
	const StepMask = (if FieldPhase ~= nil then 3 else 1) :: number
	const TargetRem = (if FieldPhase == 1 then 3 else 1) :: number
	const StartClamped = (if BandStartY > 0 then BandStartY else 0) :: number
	const BandFirstY = (StartClamped + bit32.band(TargetRem - StartClamped, StepMask)) :: number
	const BandLastY = (BandEndY - bit32.band(BandEndY - TargetRem, StepMask)) :: number
	if BandFirstY > BandLastY then
		return false
	end
	const MaxBytes = buffer.len(SpriteBuf) :: number
	for i = 0, SpriteCount - 1 do
		const Off = (i * SPRITE_STRIDE) :: number
		if Off + SPRITE_STRIDE > MaxBytes then
			break
		end
		const MinY = math.max(BandFirstY, buffer.readi16(SpriteBuf, Off + 8)) :: number
		const MaxY = math.min(BandLastY, buffer.readi16(SpriteBuf, Off + 10)) :: number
		if (MinY + bit32.band(TargetRem - MinY, StepMask)) <= MaxY then
			return true
		end
	end
	return false
end

--[=[
	Depth-tests and alpha-cutout composites staged billboard sprites across odd (or interlaced odd) scanlines in `[StripStartY, StripEndY]`.
	@param BandPixelBuf buffer -- Packed band pixel destination buffer.
	@param PixelBaseOffset number -- Byte offset of `StripStartY`'s packed row in `BandPixelBuf`.
	@param StripZBuf buffer -- Packed inverse-Z buffer aligned to `[StripStartY, StripEndY]`.
	@param ActiveWidth number -- Active logical frame width in pixels.
	@param StripStartY number -- Inclusive strip start scanline.
	@param StripEndY number -- Inclusive strip end scanline.
	@param SpriteBuf buffer -- Packed billboard sprite record slice.
	@param SpriteCount number -- Number of staged sprite records.
	@param TextureBuffers { [number]: buffer } -- Map of `TextureId -> RGBA buffer`.
	@param TextureSize number -- Square texture dimension in texels.
	@param FieldPhase number? -- Optional interlace field phase (`0` or `1`; `nil` renders all odd rows).
]=]
function QuadRendererHelper.RasterizeSpriteStrip(
	BandPixelBuf: buffer,
	PixelBaseOffset: number,
	StripZBuf: buffer,
	ActiveWidth: number,
	StripStartY: number,
	StripEndY: number,
	SpriteBuf: buffer,
	SpriteCount: number,
	TextureBuffers: { [number]: buffer },
	TextureSize: number,
	FieldPhase: number?
)
	if SpriteCount <= 0 or StripStartY > StripEndY or StripEndY < 1 or ActiveWidth <= 0 then
		return
	end
	const StepShift = (if FieldPhase ~= nil then 2 else 1) :: number
	const StepMask = (if FieldPhase ~= nil then 3 else 1) :: number
	const RowStep = (if FieldPhase ~= nil then 4 else 2) :: number
	const TargetRem = (if FieldPhase == 1 then 3 else 1) :: number
	const StartClamped = (if StripStartY > 0 then StripStartY else 0) :: number
	const StripFirstY = (StartClamped + bit32.band(TargetRem - StartClamped, StepMask)) :: number
	const StripLastY = (StripEndY - bit32.band(StripEndY - TargetRem, StepMask)) :: number
	if StripFirstY > StripLastY then
		return
	end

	const MaxW = (ActiveWidth - 1) :: number
	const TexMax = (TextureSize - 1) :: number
	const TexRowStride = (TextureSize * 4) :: number
	const DstRowStride = (ActiveWidth * 4) :: number
	const MaxSpriteBytes = buffer.len(SpriteBuf) :: number

	for i = 0, SpriteCount - 1 do
		const Off = (i * SPRITE_STRIDE) :: number
		if Off + SPRITE_STRIDE > MaxSpriteBytes then
			break
		end

		const ClampedMinY = math.max(StripFirstY, buffer.readi16(SpriteBuf, Off + 8)) :: number
		const ClampedMaxY = math.min(StripLastY, buffer.readi16(SpriteBuf, Off + 10)) :: number
		const FirstOddY = (ClampedMinY + bit32.band(TargetRem - ClampedMinY, StepMask)) :: number
		if FirstOddY > ClampedMaxY then
			continue
		end
		const MinX = math.max(0, buffer.readi16(SpriteBuf, Off + 4)) :: number
		const MaxX = math.min(MaxW, buffer.readi16(SpriteBuf, Off + 6)) :: number
		if MinX > MaxX then
			continue
		end

		const TexBuf = TextureBuffers[buffer.readu16(SpriteBuf, Off + 28)]
		if TexBuf == nil then
			continue
		end

		const QuadInvZ = buffer.readf32(SpriteBuf, Off) :: number
		const QuadLeft = buffer.readf32(SpriteBuf, Off + 12) :: number
		const QuadTop = buffer.readf32(SpriteBuf, Off + 16) :: number
		const InvQuadW = buffer.readf32(SpriteBuf, Off + 20) :: number
		const InvQuadH = buffer.readf32(SpriteBuf, Off + 24) :: number
		const AlphaCutoff = buffer.readu8(SpriteBuf, Off + 30) :: number
		const Flags = buffer.readu8(SpriteBuf, Off + 31) :: number
		const FlipX = bit32.btest(Flags, FLAG_FLIP_X)
		const HasTint = bit32.btest(Flags, FLAG_HAS_TINT)

		const UStep = ((if FlipX then -InvQuadW else InvQuadW) * TextureSize) :: number
		const BaseU = ((
			if FlipX
				then (1 - ((MinX + 0.5) - QuadLeft) * InvQuadW)
				else (((MinX + 0.5) - QuadLeft) * InvQuadW)
		) * TextureSize) :: number
		const EndU = (BaseU + (MaxX - MinX) * UStep) :: number
		const InBoundsX = (BaseU >= 0 and EndU >= 0 and BaseU < TextureSize and EndU < TextureSize) :: boolean

		const VStep = (InvQuadH * TextureSize) :: number
		const VStepRow = (VStep * RowStep) :: number
		const MinByteX, MaxByteX = MinX * 4, MaxX * 4
		const UStep4 = (UStep * 4) :: number
		local CurTexV = (((FirstOddY + 0.5) - QuadTop) * VStep) :: number
		local ZRowOff = (bit32.rshift(FirstOddY - StripFirstY, StepShift) * DstRowStride) :: number
		if HasTint then
			const MulR = math.clamp(math.floor(buffer.readf32(SpriteBuf, Off + 32) * 256 + 0.5), 0, 256) :: number
			const MulG = math.clamp(math.floor(buffer.readf32(SpriteBuf, Off + 36) * 256 + 0.5), 0, 256) :: number
			const MulB = math.clamp(math.floor(buffer.readf32(SpriteBuf, Off + 40) * 256 + 0.5), 0, 256) :: number
			for _ = FirstOddY, ClampedMaxY, RowStep do
				const TexRowOff = (math.clamp(math.floor(CurTexV), 0, TexMax) * TexRowStride) :: number
				local ZOff = (ZRowOff + MinByteX) :: number
				const RowEndOff = (ZRowOff + MaxByteX) :: number
				const UnrollLim = (RowEndOff - 12) :: number
				local CurTexU = BaseU :: number
				while ZOff <= UnrollLim do
					const Z0, Z1 = buffer.readf32(StripZBuf, ZOff), buffer.readf32(StripZBuf, ZOff + 4)
					const Z2, Z3 = buffer.readf32(StripZBuf, ZOff + 8), buffer.readf32(StripZBuf, ZOff + 12)
					if QuadInvZ <= math.min(Z0, Z1, Z2, Z3) then
						ZOff += 16; CurTexU += UStep4
						continue
					end
					for SubOff = ZOff, ZOff + 12, 4 do
						if QuadInvZ > buffer.readf32(StripZBuf, SubOff) then
							const TexX = (if InBoundsX then math.floor(CurTexU) else math.clamp(math.floor(CurTexU), 0, TexMax)) :: number
							const Texel = buffer.readu32(TexBuf, TexRowOff + TexX * 4) :: number
							if bit32.rshift(Texel, 24) >= AlphaCutoff then
								const R = bit32.rshift(bit32.band(Texel, 0xFF) * MulR, 8) :: number
								const G = bit32.rshift(bit32.band(bit32.rshift(Texel, 8), 0xFF) * MulG, 8) :: number
								const B = bit32.rshift(bit32.band(bit32.rshift(Texel, 16), 0xFF) * MulB, 8) :: number
								buffer.writeu32(BandPixelBuf, SubOff + PixelBaseOffset, bit32.bor(R, bit32.lshift(G, 8), bit32.lshift(B, 16), 0xFF000000))
								buffer.writef32(StripZBuf, SubOff, QuadInvZ)
							end
						end
						CurTexU += UStep
					end
					ZOff += 16
				end
				while ZOff <= RowEndOff do
					if QuadInvZ > buffer.readf32(StripZBuf, ZOff) then
						const TexX = (if InBoundsX then math.floor(CurTexU) else math.clamp(math.floor(CurTexU), 0, TexMax)) :: number
						const Texel = buffer.readu32(TexBuf, TexRowOff + TexX * 4) :: number
						if bit32.rshift(Texel, 24) >= AlphaCutoff then
							const R = bit32.rshift(bit32.band(Texel, 0xFF) * MulR, 8) :: number
							const G = bit32.rshift(bit32.band(bit32.rshift(Texel, 8), 0xFF) * MulG, 8) :: number
							const B = bit32.rshift(bit32.band(bit32.rshift(Texel, 16), 0xFF) * MulB, 8) :: number
							buffer.writeu32(BandPixelBuf, ZOff + PixelBaseOffset, bit32.bor(R, bit32.lshift(G, 8), bit32.lshift(B, 16), 0xFF000000))
							buffer.writef32(StripZBuf, ZOff, QuadInvZ)
						end
					end
					CurTexU += UStep; ZOff += 4
				end
				CurTexV += VStepRow
				ZRowOff += DstRowStride
			end
		else
			for _ = FirstOddY, ClampedMaxY, RowStep do
				const TexRowOff = (math.clamp(math.floor(CurTexV), 0, TexMax) * TexRowStride) :: number
				local ZOff = (ZRowOff + MinByteX) :: number
				const RowEndOff = (ZRowOff + MaxByteX) :: number
				const UnrollLim = (RowEndOff - 12) :: number
				local CurTexU = BaseU :: number
				while ZOff <= UnrollLim do
					const Z0, Z1 = buffer.readf32(StripZBuf, ZOff), buffer.readf32(StripZBuf, ZOff + 4)
					const Z2, Z3 = buffer.readf32(StripZBuf, ZOff + 8), buffer.readf32(StripZBuf, ZOff + 12)
					if QuadInvZ <= math.min(Z0, Z1, Z2, Z3) then
						ZOff += 16; CurTexU += UStep4
						continue
					end
					for SubOff = ZOff, ZOff + 12, 4 do
						if QuadInvZ > buffer.readf32(StripZBuf, SubOff) then
							const TexX = (if InBoundsX then math.floor(CurTexU) else math.clamp(math.floor(CurTexU), 0, TexMax)) :: number
							const Texel = buffer.readu32(TexBuf, TexRowOff + TexX * 4) :: number
							if bit32.rshift(Texel, 24) >= AlphaCutoff then
								buffer.writeu32(BandPixelBuf, SubOff + PixelBaseOffset, bit32.bor(Texel, 0xFF000000))
								buffer.writef32(StripZBuf, SubOff, QuadInvZ)
							end
						end
						CurTexU += UStep
					end
					ZOff += 16
				end
				while ZOff <= RowEndOff do
					if QuadInvZ > buffer.readf32(StripZBuf, ZOff) then
						const TexX = (if InBoundsX then math.floor(CurTexU) else math.clamp(math.floor(CurTexU), 0, TexMax)) :: number
						const Texel = buffer.readu32(TexBuf, TexRowOff + TexX * 4) :: number
						if bit32.rshift(Texel, 24) >= AlphaCutoff then
							buffer.writeu32(BandPixelBuf, ZOff + PixelBaseOffset, bit32.bor(Texel, 0xFF000000))
							buffer.writef32(StripZBuf, ZOff, QuadInvZ)
						end
					end
					CurTexU += UStep; ZOff += 4
				end
				CurTexV += VStepRow
				ZRowOff += DstRowStride
			end
		end
	end
end

--[=[
	Depth-tests and composites staged billboard sprites across an entire worker Y-band.
	@param BandPixelBuf buffer -- Packed band pixel destination buffer.
	@param BandZBuf buffer -- Packed inverse-Z buffer aligned to `[BandStartY, BandEndY]`.
	@param ActiveWidth number -- Active logical frame width in pixels.
	@param BandStartY number -- Inclusive band start scanline.
	@param BandEndY number -- Inclusive band end scanline.
	@param SpriteBuf buffer -- Packed billboard sprite record slice.
	@param SpriteCount number -- Number of staged sprite records.
	@param TextureBuffers { [number]: buffer } -- Map of `TextureId -> RGBA buffer`.
	@param TextureSize number -- Square texture dimension in texels.
	@param FieldPhase number? -- Optional interlace field phase (`0` or `1`; `nil` renders all odd rows).
]=]
function QuadRendererHelper.RasterizeSpriteBand(
	BandPixelBuf: buffer,
	BandZBuf: buffer,
	ActiveWidth: number,
	BandStartY: number,
	BandEndY: number,
	SpriteBuf: buffer,
	SpriteCount: number,
	TextureBuffers: { [number]: buffer },
	TextureSize: number,
	FieldPhase: number?
)
	QuadRendererHelper.RasterizeSpriteStrip(
		BandPixelBuf, 0, BandZBuf, ActiveWidth, BandStartY, BandEndY,
		SpriteBuf, SpriteCount, TextureBuffers, TextureSize, FieldPhase
	)
end

return QuadRendererHelper
