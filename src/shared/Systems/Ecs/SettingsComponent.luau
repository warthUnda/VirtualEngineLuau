local EcsConfigs = require(game.ReplicatedStorage.Shared.Configs.EcsConfigs)

local SettingsStride = EcsConfigs.SettingsStride
local OopIdBitOffset = EcsConfigs.OopIdBitOffset
local OopIdBitCount = EcsConfigs.OopIdBitCount
local MaxOopObjects = EcsConfigs.MaxOopObjects

-- bits 0..21 hold settings flags (bit 1 = CanCollide, bit 2 = IsVisible, bit 3 = Anchored,
-- bits 5..12 = TextureId, bits 13..15 = ShapeId); bits 22..31 are reserved for the 10-bit OOP ID (0 = none)
local DEFAULT_SETTINGS = bit32.bor(
	bit32.lshift(1, 1),
	bit32.lshift(1, 2),
	bit32.lshift(1, 3)
)

local SettingsComponent = {}

function SettingsComponent.WriteSettings(Id: number, BitfieldBuffer: buffer, Bitfield: number?)
	local BitField = Bitfield or DEFAULT_SETTINGS
	buffer.writeu32(BitfieldBuffer, (Id - 1) * SettingsStride, BitField)
end

function SettingsComponent.WriteOopId(Id: number, BitfieldBuffer: buffer, OopId: number)
	assert(OopId >= 0 and OopId <= MaxOopObjects, "OopId exceeds 10-bit Settings allocation")

	local Offset = (Id - 1) * SettingsStride
	local CurrentSettings = buffer.readu32(BitfieldBuffer, Offset)
	local UpdatedSettings = bit32.replace(CurrentSettings, OopId, OopIdBitOffset, OopIdBitCount)
	buffer.writeu32(BitfieldBuffer, Offset, UpdatedSettings)
end

function SettingsComponent.ReadOopId(Id: number, BitfieldBuffer: buffer): number
	local CurrentSettings = buffer.readu32(BitfieldBuffer, (Id - 1) * SettingsStride)
	return bit32.extract(CurrentSettings, OopIdBitOffset, OopIdBitCount)
end

return SettingsComponent
