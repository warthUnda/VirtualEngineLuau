--!strict
--!native
--!optimize 2

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Imports --
const RenderConfig =
	require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Configs"):WaitForChild("RenderConfig"))

-- Settings --
const SPRITE_STRIDE = RenderConfig.SpriteQuadStride :: number
const FLAG_FLIP_X = 1 :: number
const FLAG_HAS_TINT = 2 :: number

-- Variables --
local QuadRendererHelper = {
	SpriteStride = SPRITE_STRIDE,
	FlagFlipX = FLAG_FLIP_X,
	FlagHasTint = FLAG_HAS_TINT,
}

-- Functions --

--[=[
	Writes one `48B` projected sprite quad record into `OutBuf` at `SpriteIndex`.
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
	Returns whether any staged sprite in `[0 .. SpriteCount - 1]` overlaps `[BandStartY, BandEndY]`.
]=]
function QuadRendererHelper.HasBandOverlap(
	SpriteBuf: buffer,
	SpriteCount: number,
	BandStartY: number,
	BandEndY: number
): boolean
	if SpriteCount <= 0 or BandStartY > BandEndY then
		return false
	end
	const MaxBytes = buffer.len(SpriteBuf) :: number
	for i = 0, SpriteCount - 1 do
		const Off = i * SPRITE_STRIDE :: number
		if Off + SPRITE_STRIDE > MaxBytes then
			break
		end
		if buffer.readi16(SpriteBuf, Off + 8) <= BandEndY and buffer.readi16(SpriteBuf, Off + 10) >= BandStartY then
			return true
		end
	end
	return false
end

--[=[
	Depth-tests and alpha-cutout composites staged billboard sprites into `[BandStartY, BandEndY]`.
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
	TextureSize: number
)
	if SpriteCount <= 0 or BandStartY > BandEndY or ActiveWidth <= 0 then
		return
	end

	const MaxW = ActiveWidth - 1 :: number
	const TexMax = TextureSize - 1 :: number
	const TexRowStride = TextureSize * 4 :: number
	const DstRowStride = ActiveWidth * 4 :: number
	const MaxSpriteBytes = buffer.len(SpriteBuf) :: number

	for i = 0, SpriteCount - 1 do
		const Off = i * SPRITE_STRIDE :: number
		if Off + SPRITE_STRIDE > MaxSpriteBytes then
			break
		end

		const MinY = math.max(BandStartY, buffer.readi16(SpriteBuf, Off + 8)) :: number
		const MaxY = math.min(BandEndY, buffer.readi16(SpriteBuf, Off + 10)) :: number
		if MinY > MaxY then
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

		const UStep = (if FlipX then -InvQuadW else InvQuadW) * TextureSize :: number
		const BaseU = (
			if FlipX
				then (1 - ((MinX + 0.5) - QuadLeft) * InvQuadW)
				else (((MinX + 0.5) - QuadLeft) * InvQuadW)
		) * TextureSize :: number
		const EndU = BaseU + (MaxX - MinX) * UStep :: number
		const InBoundsX = (BaseU >= 0 and EndU >= 0 and BaseU < TextureSize and EndU < TextureSize) :: boolean

		const VStep = InvQuadH * TextureSize :: number
		local CurTexV = ((MinY + 0.5) - QuadTop) * VStep :: number
		const MinByteX, MaxByteX = MinX * 4, MaxX * 4
		if HasTint then
			const MulR = math.clamp(math.floor(buffer.readf32(SpriteBuf, Off + 32) * 256 + 0.5), 0, 256) :: number
			const MulG = math.clamp(math.floor(buffer.readf32(SpriteBuf, Off + 36) * 256 + 0.5), 0, 256) :: number
			const MulB = math.clamp(math.floor(buffer.readf32(SpriteBuf, Off + 40) * 256 + 0.5), 0, 256) :: number
			for Y = MinY, MaxY do
				const TexRowOff = math.clamp(math.floor(CurTexV), 0, TexMax) * TexRowStride :: number
				const DstRowOff = (Y - BandStartY) * DstRowStride :: number
				local CurTexU = BaseU :: number
				for DstOff = DstRowOff + MinByteX, DstRowOff + MaxByteX, 4 do
					if QuadInvZ > buffer.readf32(BandZBuf, DstOff) then
						const TexX = if InBoundsX then math.floor(CurTexU) else math.clamp(math.floor(CurTexU), 0, TexMax) :: number
						const Texel = buffer.readu32(TexBuf, TexRowOff + TexX * 4) :: number
						if bit32.rshift(Texel, 24) >= AlphaCutoff then
							const R = bit32.rshift(bit32.band(Texel, 0xFF) * MulR, 8) :: number
							const G = bit32.rshift(bit32.band(bit32.rshift(Texel, 8), 0xFF) * MulG, 8) :: number
							const B = bit32.rshift(bit32.band(bit32.rshift(Texel, 16), 0xFF) * MulB, 8) :: number
							buffer.writeu32(BandPixelBuf, DstOff, bit32.bor(R, bit32.lshift(G, 8), bit32.lshift(B, 16), 0xFF000000))
							buffer.writef32(BandZBuf, DstOff, QuadInvZ)
						end
					end
					CurTexU += UStep
				end
				CurTexV += VStep
			end
		else
			for Y = MinY, MaxY do
				const TexRowOff = math.clamp(math.floor(CurTexV), 0, TexMax) * TexRowStride :: number
				const DstRowOff = (Y - BandStartY) * DstRowStride :: number
				local CurTexU = BaseU :: number
				for DstOff = DstRowOff + MinByteX, DstRowOff + MaxByteX, 4 do
					if QuadInvZ > buffer.readf32(BandZBuf, DstOff) then
						const TexX = if InBoundsX then math.floor(CurTexU) else math.clamp(math.floor(CurTexU), 0, TexMax) :: number
						const Texel = buffer.readu32(TexBuf, TexRowOff + TexX * 4) :: number
						if bit32.rshift(Texel, 24) >= AlphaCutoff then
							buffer.writeu32(BandPixelBuf, DstOff, bit32.bor(Texel, 0xFF000000))
							buffer.writef32(BandZBuf, DstOff, QuadInvZ)
						end
					end
					CurTexU += UStep
				end
				CurTexV += VStep
			end
		end
	end
end

return QuadRendererHelper
