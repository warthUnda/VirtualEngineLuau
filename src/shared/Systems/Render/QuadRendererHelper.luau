--!strict
--!native
--!optimize 2

--[=[
	@class QuadRendererHelper
	Flat 48-byte binary sprite record layout, O(N) band overlap query, and
	parallel Y-band billboard sprite rasterization with per-pixel InvZ testing.
]=]

const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

const RenderConfig =
	require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Configs"):WaitForChild("RenderConfig"))

const SPRITE_STRIDE = (RenderConfig.SpriteQuadStride or 48) :: number
const FLAG_FLIP_X = 1 :: number
const FLAG_HAS_TINT = 2 :: number

local QuadRendererHelper = {
	SpriteStride = SPRITE_STRIDE,
	FlagFlipX = FLAG_FLIP_X,
	FlagHasTint = FLAG_HAS_TINT,
}

--[=[
	Packs one projected billboard sprite into `OutBuf` at `SpriteIndex * 48`.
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
	Returns true if any staged sprite overlaps the inclusive scanline band `[BandStartY, BandEndY]`.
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
		const MinY = buffer.readi16(SpriteBuf, Off + 8) :: number
		const MaxY = buffer.readi16(SpriteBuf, Off + 10) :: number
		if MinY <= BandEndY and MaxY >= BandStartY then
			return true
		end
	end
	return false
end

--[=[
	Composites staged billboard sprites overlapping `[BandStartY, BandEndY]`
	into band-local `BandPixelBuf` and `BandZBuf` in parallel worker threads.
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

		const TextureId = buffer.readu16(SpriteBuf, Off + 28) :: number
		const TexBuf = TextureBuffers[TextureId]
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
		const TintR = buffer.readf32(SpriteBuf, Off + 32) :: number
		const TintG = buffer.readf32(SpriteBuf, Off + 36) :: number
		const TintB = buffer.readf32(SpriteBuf, Off + 40) :: number

		const UStep = (if FlipX then -InvQuadW else InvQuadW) * TextureSize :: number
		const BaseU = (if FlipX then (1 - ((MinX + 0.5) - QuadLeft) * InvQuadW) else (((MinX + 0.5) - QuadLeft) * InvQuadW)) * TextureSize :: number

		for Y = MinY, MaxY do
			const V = ((Y + 0.5) - QuadTop) * InvQuadH :: number
			const TexY = math.clamp(math.floor(V * TextureSize), 0, TexMax) :: number
			const TexRowOff = TexY * TexRowStride :: number
			const DstRowOff = (Y - BandStartY) * DstRowStride :: number
			local CurTexU = BaseU :: number

			for DstOff = DstRowOff + MinX * 4, DstRowOff + MaxX * 4, 4 do
				if QuadInvZ > buffer.readf32(BandZBuf, DstOff) then
					const TexX = math.clamp(math.floor(CurTexU), 0, TexMax) :: number
					local Texel = buffer.readu32(TexBuf, TexRowOff + TexX * 4) :: number
					const Alpha = bit32.rshift(Texel, 24) :: number
					if Alpha >= AlphaCutoff then
						if HasTint then
							const R = math.floor(bit32.band(Texel, 0xFF) * TintR) :: number
							const G = math.floor(bit32.band(bit32.rshift(Texel, 8), 0xFF) * TintG) :: number
							const B = math.floor(bit32.band(bit32.rshift(Texel, 16), 0xFF) * TintB) :: number
							Texel = bit32.bor(R, bit32.lshift(G, 8), bit32.lshift(B, 16), 0xFF000000)
						else
							Texel = bit32.bor(Texel, 0xFF000000)
						end
						buffer.writeu32(BandPixelBuf, DstOff, Texel)
						buffer.writef32(BandZBuf, DstOff, QuadInvZ)
					end
				end
				CurTexU += UStep
			end
		end
	end
end

return QuadRendererHelper
