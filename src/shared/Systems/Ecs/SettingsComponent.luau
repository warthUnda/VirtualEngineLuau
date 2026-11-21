local EcsConfigs = require(game.ReplicatedStorage.Shared.Configs.EcsConfigs)

local SettingsStride = EcsConfigs.SettingsStride
local OopIdBitOffset = EcsConfigs.OopIdBitOffset
local OopIdBitCount = EcsConfigs.OopIdBitCount
local MaxOopObjects = EcsConfigs.MaxOopObjects

-- bits 0..21 hold settings flags; bits 22..31 are reserved for the 10-bit OOP ID (0 = none)
local DEFAULT_SETTINGS = bit32.bor(
	bit32.lshift(1, 0),
	bit32.lshift(1, 1),
	bit32.lshift(1, 2),
	bit32.lshift(0, 3),
	bit32.lshift(1, 4),
	bit32.lshift(0, 5),
	bit32.lshift(1, 6),
	bit32.lshift(1, 7),
	bit32.lshift(0, 8),
	bit32.lshift(0, 9),
	bit32.lshift(1, 10),
	bit32.lshift(0, 11),
	bit32.lshift(1, 12),
	bit32.lshift(0, 13),
	bit32.lshift(0, 14),
	bit32.lshift(1, 15),
	bit32.lshift(0, 16),
	bit32.lshift(0, 17),
	bit32.lshift(1, 18),
	bit32.lshift(0, 19),
	bit32.lshift(1, 20),
	bit32.lshift(0, 21)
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
