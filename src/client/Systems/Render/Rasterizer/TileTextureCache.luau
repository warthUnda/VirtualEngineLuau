--!strict
--!optimize 2

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Libraries --
const RenderConfig = require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Configs"):WaitForChild("RenderConfig"))

-- Settings --
const RAW_SLOTS = math.max(2, RenderConfig.ShadedTextureCacheSlots or 4) :: number
const CACHE_SLOT_COUNT = (RAW_SLOTS - RAW_SLOTS % 2) :: number
const SET_COUNT = (CACHE_SLOT_COUNT // 2) :: number

-- Variables --
local LastHitSlot = 1 :: number

const CachedSourceBufs = table.create(CACHE_SLOT_COUNT) :: { buffer? }
const CachedShadeKeys = table.create(CACHE_SLOT_COUNT, -1) :: { number }
const CachedByteLens = table.create(CACHE_SLOT_COUNT, 0) :: { number }
const SetMruWay = table.create(SET_COUNT, 1) :: { number }
const CachedShadedBufs = table.create(CACHE_SLOT_COUNT) :: { buffer? }

local TileTextureCache = {
	CacheSize = CACHE_SLOT_COUNT,
}

function TileTextureCache.GetAllocatedBytes(): number
	local Total = 0 :: number
	for SlotIdx = 1, CACHE_SLOT_COUNT do
		const Buf = CachedShadedBufs[SlotIdx]
		if Buf ~= nil then
			Total += buffer.len(Buf)
		end
	end
	return Total
end

-- Functions --

local function computeSetBaseSlot(ActiveTex: buffer, ShadeKey: number): (number, number)
	const TexSeed = if buffer.len(ActiveTex) >= 4 then buffer.readu32(ActiveTex, 0) else 0 :: number
	const Mixed = bit32.bxor(ShadeKey, bit32.lrotate(TexSeed, 13)) :: number
	const Hash = bit32.bxor(Mixed, bit32.rshift(Mixed, 7), bit32.rshift(Mixed, 15)) :: number
	const SetIdx = (Hash % SET_COUNT) :: number
	return SetIdx + 1, SetIdx * 2 + 1
end

local function packRgbTexel(TexCol: number, ShadeR: number, ShadeG: number, ShadeB: number): number
	return bit32.bor(
		bit32.rshift(bit32.band(TexCol, 0xFF) * ShadeR, 8),
		bit32.lshift(bit32.rshift(bit32.band(bit32.rshift(TexCol, 8), 0xFF) * ShadeG, 8), 8),
		bit32.lshift(bit32.rshift(bit32.band(bit32.rshift(TexCol, 16), 0xFF) * ShadeB, 8), 16),
		0xFF000000
	)
end

--[=[
	Performs an $O(1)$ 2-way set-associative lookup for a pre-shaded `(ActiveTex, ShadeKey)` buffer.
]=]
function TileTextureCache.FindCached(ActiveTex: buffer, ShadeKey: number, TotalBytes: number): buffer?
	if
		CachedSourceBufs[LastHitSlot] == ActiveTex
		and CachedShadeKeys[LastHitSlot] == ShadeKey
		and CachedByteLens[LastHitSlot] == TotalBytes
	then
		return CachedShadedBufs[LastHitSlot]
	end

	const SetOneIdx, SlotA = computeSetBaseSlot(ActiveTex, ShadeKey)
	if
		CachedSourceBufs[SlotA] == ActiveTex
		and CachedShadeKeys[SlotA] == ShadeKey
		and CachedByteLens[SlotA] == TotalBytes
	then
		LastHitSlot = SlotA
		SetMruWay[SetOneIdx] = 0
		return CachedShadedBufs[SlotA]
	end

	const SlotB = SlotA + 1 :: number
	if
		CachedSourceBufs[SlotB] == ActiveTex
		and CachedShadeKeys[SlotB] == ShadeKey
		and CachedByteLens[SlotB] == TotalBytes
	then
		LastHitSlot = SlotB
		SetMruWay[SetOneIdx] = 1
		return CachedShadedBufs[SlotB]
	end

	return nil
end

--[=[
	Returns a pre-shaded ABGR texture buffer for `(ActiveTex, PackedColor)`, populating a 2-way cache slot on miss.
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

	const SetOneIdx, SlotA = computeSetBaseSlot(ActiveTex, ShadeKey)
	const VictimWay = if SetMruWay[SetOneIdx] == 0 then 1 else 0 :: number
	const TargetSlot = SlotA + VictimWay :: number
	SetMruWay[SetOneIdx] = VictimWay
	LastHitSlot = TargetSlot

	local OutBuf = CachedShadedBufs[TargetSlot]
	if OutBuf == nil or buffer.len(OutBuf) < TotalBytes then
		OutBuf = buffer.create(TotalBytes)
		CachedShadedBufs[TargetSlot] = OutBuf
	end

	CachedSourceBufs[TargetSlot] = ActiveTex
	CachedShadeKeys[TargetSlot] = ShadeKey
	CachedByteLens[TargetSlot] = TotalBytes

	local ShadeR = bit32.band(PackedColor, 0xFF) :: number
	local ShadeG = bit32.band(bit32.rshift(PackedColor, 8), 0xFF) :: number
	local ShadeB = bit32.band(bit32.rshift(PackedColor, 16), 0xFF) :: number
	ShadeR = if ShadeR > 0 then ShadeR + 1 else 0
	ShadeG = if ShadeG > 0 then ShadeG + 1 else 0
	ShadeB = if ShadeB > 0 then ShadeB + 1 else 0

	const LastByte = TotalBytes - 4 :: number
	const UnrollLim = LastByte - 12 :: number
	local Off = 0 :: number

	if ShadeR >= 256 and ShadeG >= 256 and ShadeB >= 256 then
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
		while Off <= UnrollLim do
			const T0, T1 = buffer.readu32(ActiveTex, Off), buffer.readu32(ActiveTex, Off + 4)
			const T2, T3 = buffer.readu32(ActiveTex, Off + 8), buffer.readu32(ActiveTex, Off + 12)
			buffer.writeu32(
				OutBuf, Off,
				bit32.bor(
					bit32.band(bit32.rshift(bit32.band(T0, 0x00FF00FF) * ShadeR, 8), 0x00FF00FF),
					bit32.band(bit32.rshift(bit32.band(T0, 0x0000FF00) * ShadeR, 8), 0x0000FF00),
					0xFF000000
				)
			)
			buffer.writeu32(
				OutBuf, Off + 4,
				bit32.bor(
					bit32.band(bit32.rshift(bit32.band(T1, 0x00FF00FF) * ShadeR, 8), 0x00FF00FF),
					bit32.band(bit32.rshift(bit32.band(T1, 0x0000FF00) * ShadeR, 8), 0x0000FF00),
					0xFF000000
				)
			)
			buffer.writeu32(
				OutBuf, Off + 8,
				bit32.bor(
					bit32.band(bit32.rshift(bit32.band(T2, 0x00FF00FF) * ShadeR, 8), 0x00FF00FF),
					bit32.band(bit32.rshift(bit32.band(T2, 0x0000FF00) * ShadeR, 8), 0x0000FF00),
					0xFF000000
				)
			)
			buffer.writeu32(
				OutBuf, Off + 12,
				bit32.bor(
					bit32.band(bit32.rshift(bit32.band(T3, 0x00FF00FF) * ShadeR, 8), 0x00FF00FF),
					bit32.band(bit32.rshift(bit32.band(T3, 0x0000FF00) * ShadeR, 8), 0x0000FF00),
					0xFF000000
				)
			)
			Off += 16
		end
		while Off <= LastByte do
			const TexCol = buffer.readu32(ActiveTex, Off) :: number
			buffer.writeu32(
				OutBuf, Off,
				bit32.bor(
					bit32.band(bit32.rshift(bit32.band(TexCol, 0x00FF00FF) * ShadeR, 8), 0x00FF00FF),
					bit32.band(bit32.rshift(bit32.band(TexCol, 0x0000FF00) * ShadeR, 8), 0x0000FF00),
					0xFF000000
				)
			)
			Off += 4
		end
	else
		while Off <= UnrollLim do
			buffer.writeu32(OutBuf, Off, packRgbTexel(buffer.readu32(ActiveTex, Off), ShadeR, ShadeG, ShadeB))
			buffer.writeu32(OutBuf, Off + 4, packRgbTexel(buffer.readu32(ActiveTex, Off + 4), ShadeR, ShadeG, ShadeB))
			buffer.writeu32(OutBuf, Off + 8, packRgbTexel(buffer.readu32(ActiveTex, Off + 8), ShadeR, ShadeG, ShadeB))
			buffer.writeu32(OutBuf, Off + 12, packRgbTexel(buffer.readu32(ActiveTex, Off + 12), ShadeR, ShadeG, ShadeB))
			Off += 16
		end
		while Off <= LastByte do
			buffer.writeu32(OutBuf, Off, packRgbTexel(buffer.readu32(ActiveTex, Off), ShadeR, ShadeG, ShadeB))
			Off += 4
		end
	end

	return OutBuf
end

return TileTextureCache
