--!strict
--!native
--!optimize 2

--[=[
	@class TileTextureCache
	16-slot Clock-LRU pre-shaded RGBA texture cache per VM, accelerating fullbright,
	SWAR grayscale, and Night RGB colored surface lighting.
]=]

const RenderConfig = require(script.Parent.Parent.Parent.Parent:WaitForChild("Configs"):WaitForChild("RenderConfig"))

const CACHE_SLOT_COUNT = (RenderConfig.ShadedTextureCacheSlots or 16) :: number
const DEFAULT_TEX_SIZE = (RenderConfig.TextureSize or 64) :: number
const MAX_TEX_SLOT_BYTES = (DEFAULT_TEX_SIZE * DEFAULT_TEX_SIZE * 4) :: number

local ClockHand = 1 :: number
local LastHitSlot = 1 :: number

const CachedSourceBufs = table.create(CACHE_SLOT_COUNT) :: { buffer? }
const CachedShadeKeys = table.create(CACHE_SLOT_COUNT, -1) :: { number }
const CachedByteLens = table.create(CACHE_SLOT_COUNT, 0) :: { number }
const CachedRefBits = table.create(CACHE_SLOT_COUNT, 0) :: { number }
const CachedShadedBufs = table.create(CACHE_SLOT_COUNT) :: { buffer }
for SlotIdx = 1, CACHE_SLOT_COUNT do
	CachedShadedBufs[SlotIdx] = buffer.create(MAX_TEX_SLOT_BYTES)
end

local TileTextureCache = {}
local StatHits = 0 :: number
local StatMisses = 0 :: number

function TileTextureCache.ConsumeStats(): (number, number)
	const H, M = StatHits, StatMisses
	StatHits, StatMisses = 0, 0
	return H, M
end

--[=[
	Probes the Clock-LRU cache without allocating or shading on a miss.
	@param ActiveTex buffer
	@param ShadeKey number
	@param TotalBytes number
	@return buffer?
]=]
function TileTextureCache.FindCached(ActiveTex: buffer, ShadeKey: number, TotalBytes: number): buffer?
	if
		CachedSourceBufs[LastHitSlot] == ActiveTex
		and CachedShadeKeys[LastHitSlot] == ShadeKey
		and CachedByteLens[LastHitSlot] == TotalBytes
	then
		CachedRefBits[LastHitSlot] = 1
		StatHits += 1
		return CachedShadedBufs[LastHitSlot]
	end

	for SlotIdx = 1, CACHE_SLOT_COUNT do
		if
			CachedSourceBufs[SlotIdx] == ActiveTex
			and CachedShadeKeys[SlotIdx] == ShadeKey
			and CachedByteLens[SlotIdx] == TotalBytes
		then
			LastHitSlot = SlotIdx
			CachedRefBits[SlotIdx] = 1
			StatHits += 1
			return CachedShadedBufs[SlotIdx]
		end
	end
	return nil
end

--[=[
	Returns a pre-shaded RGBA texture buffer modulated by `PackedColor` (RGB).
	@param ActiveTex buffer
	@param PackedColor number
	@param TexW number
	@param TexH number
	@return buffer
]=]
function TileTextureCache.GetShadedTexture(
	ActiveTex: buffer,
	PackedColor: number,
	TexW: number,
	TexH: number
): buffer
	const TotalBytes = TexW * TexH * 4 :: number
	const ShadeKey = bit32.band(PackedColor, 0x00FFFFFF) :: number
	const Hit = TileTextureCache.FindCached(ActiveTex, ShadeKey, TotalBytes)
	if Hit ~= nil then
		return Hit
	end
	StatMisses += 1

	local TargetSlot = ClockHand :: number
	for _ = 1, CACHE_SLOT_COUNT * 2 do
		if CachedRefBits[TargetSlot] == 0 then
			break
		end
		CachedRefBits[TargetSlot] = 0
		TargetSlot = if TargetSlot >= CACHE_SLOT_COUNT then 1 else TargetSlot + 1
	end
	LastHitSlot = TargetSlot
	ClockHand = if TargetSlot >= CACHE_SLOT_COUNT then 1 else TargetSlot + 1

	local OutBuf = CachedShadedBufs[TargetSlot] :: buffer
	if buffer.len(OutBuf) < TotalBytes then
		OutBuf = buffer.create(TotalBytes)
		CachedShadedBufs[TargetSlot] = OutBuf
	end

	CachedSourceBufs[TargetSlot] = ActiveTex
	CachedShadeKeys[TargetSlot] = ShadeKey
	CachedByteLens[TargetSlot] = TotalBytes
	CachedRefBits[TargetSlot] = 1

	local ShadeR = bit32.band(PackedColor, 0xFF) :: number
	local ShadeG = bit32.band(bit32.rshift(PackedColor, 8), 0xFF) :: number
	local ShadeB = bit32.band(bit32.rshift(PackedColor, 16), 0xFF) :: number
	ShadeR = if ShadeR > 0 then ShadeR + 1 else 0
	ShadeG = if ShadeG > 0 then ShadeG + 1 else 0
	ShadeB = if ShadeB > 0 then ShadeB + 1 else 0

	const LastByte = TotalBytes - 4 :: number
	if ShadeR >= 256 and ShadeG >= 256 and ShadeB >= 256 then
		local Off = 0 :: number
		const UnrollLim = LastByte - 12 :: number
		while Off <= UnrollLim do
			buffer.writeu32(OutBuf, Off, bit32.bor(buffer.readu32(ActiveTex, Off), 0xFF000000))
			buffer.writeu32(OutBuf, Off + 4, bit32.bor(buffer.readu32(ActiveTex, Off + 4), 0xFF000000))
			buffer.writeu32(OutBuf, Off + 8, bit32.bor(buffer.readu32(ActiveTex, Off + 8), 0xFF000000))
			buffer.writeu32(OutBuf, Off + 12, bit32.bor(buffer.readu32(ActiveTex, Off + 12), 0xFF000000))
			Off += 16
		end
		while Off <= LastByte do
			buffer.writeu32(OutBuf, Off, bit32.bor(buffer.readu32(ActiveTex, Off), 0xFF000000))
			Off += 4
		end
	elseif ShadeR == ShadeG and ShadeG == ShadeB then
		local Off = 0 :: number
		const UnrollLim = LastByte - 12 :: number
		while Off <= UnrollLim do
			const T0 = buffer.readu32(ActiveTex, Off) :: number
			buffer.writeu32(OutBuf, Off, bit32.bor(
				bit32.band(bit32.rshift(bit32.band(T0, 0x00FF00FF) * ShadeR, 8), 0x00FF00FF),
				bit32.band(bit32.rshift(bit32.band(T0, 0x0000FF00) * ShadeR, 8), 0x0000FF00),
				0xFF000000
			))
			const T1 = buffer.readu32(ActiveTex, Off + 4) :: number
			buffer.writeu32(OutBuf, Off + 4, bit32.bor(
				bit32.band(bit32.rshift(bit32.band(T1, 0x00FF00FF) * ShadeR, 8), 0x00FF00FF),
				bit32.band(bit32.rshift(bit32.band(T1, 0x0000FF00) * ShadeR, 8), 0x0000FF00),
				0xFF000000
			))
			const T2 = buffer.readu32(ActiveTex, Off + 8) :: number
			buffer.writeu32(OutBuf, Off + 8, bit32.bor(
				bit32.band(bit32.rshift(bit32.band(T2, 0x00FF00FF) * ShadeR, 8), 0x00FF00FF),
				bit32.band(bit32.rshift(bit32.band(T2, 0x0000FF00) * ShadeR, 8), 0x0000FF00),
				0xFF000000
			))
			const T3 = buffer.readu32(ActiveTex, Off + 12) :: number
			buffer.writeu32(OutBuf, Off + 12, bit32.bor(
				bit32.band(bit32.rshift(bit32.band(T3, 0x00FF00FF) * ShadeR, 8), 0x00FF00FF),
				bit32.band(bit32.rshift(bit32.band(T3, 0x0000FF00) * ShadeR, 8), 0x0000FF00),
				0xFF000000
			))
			Off += 16
		end
		while Off <= LastByte do
			const TexCol = buffer.readu32(ActiveTex, Off) :: number
			const OutRB = bit32.band(bit32.rshift(bit32.band(TexCol, 0x00FF00FF) * ShadeR, 8), 0x00FF00FF) :: number
			const OutG = bit32.band(bit32.rshift(bit32.band(TexCol, 0x0000FF00) * ShadeR, 8), 0x0000FF00) :: number
			buffer.writeu32(OutBuf, Off, bit32.bor(OutRB, OutG, 0xFF000000))
			Off += 4
		end
	else
		for Off = 0, LastByte, 4 do
			const TexCol = buffer.readu32(ActiveTex, Off) :: number
			const OutR = bit32.rshift(bit32.band(TexCol, 0xFF) * ShadeR, 8) :: number
			const OutG = bit32.rshift(bit32.band(bit32.rshift(TexCol, 8), 0xFF) * ShadeG, 8) :: number
			const OutB = bit32.rshift(bit32.band(bit32.rshift(TexCol, 16), 0xFF) * ShadeB, 8) :: number
			buffer.writeu32(OutBuf, Off, bit32.bor(OutR, bit32.lshift(OutG, 8), bit32.lshift(OutB, 16), 0xFF000000))
		end
	end

	return OutBuf
end

return TileTextureCache
