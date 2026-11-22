local EcsConfigs = require(game.ReplicatedStorage.Shared.Configs.EcsConfigs)

local SettingsStride = EcsConfigs.SettingsStride
local OopIdBitOffset = EcsConfigs.OopIdBitOffset
local OopIdBitCount = EcsConfigs.OopIdBitCount
local MaxOopObjects = EcsConfigs.MaxOopObjects

-- settings layout (one u32 per entity)
-- bit 0       alive
-- bit 1       should render
-- bit 2       has oop object
-- bits 3-6    shape id (0 to 15)
-- bits 7-21   other flags
-- bits 22-31  oop id
local ALIVE_BIT = 0
local SHOULD_RENDER_BIT = 1
local HAS_OOP_BIT = 2
local SHAPE_ID_BIT_OFFSET = 3
local SHAPE_ID_BIT_COUNT = 4
local MAX_SHAPE_ID = bit32.lshift(1, SHAPE_ID_BIT_COUNT) - 1

local ALIVE_MASK = bit32.lshift(1, ALIVE_BIT)
local SHOULD_RENDER_MASK = bit32.lshift(1, SHOULD_RENDER_BIT)
local HAS_OOP_MASK = bit32.lshift(1, HAS_OOP_BIT)

-- bits 0 to 21, everything under the oop id
local FLAGS_MASK = bit32.lshift(1, OopIdBitOffset) - 1

-- what we keep when flags get rewritten: has oop bit + the oop id
local OOP_LINK_MASK = bit32.bor(bit32.band(bit32.bnot(FLAGS_MASK), 0xFFFFFFFF), HAS_OOP_MASK)

-- old defaults for the other flags (bits 7, 10, 12, 15, 18, 20)
-- bits 2, 4 and 6 are 0 now since they're has oop and shape id
local DEFAULT_OTHER_FLAG_BITS = { 7, 10, 12, 15, 18, 20 }

local DEFAULT_SETTINGS = bit32.bor(ALIVE_MASK, SHOULD_RENDER_MASK)
for _, Bit in DEFAULT_OTHER_FLAG_BITS do
	DEFAULT_SETTINGS = bit32.bor(DEFAULT_SETTINGS, bit32.lshift(1, Bit))
end

local SettingsComponent = {}

SettingsComponent.AliveMask = ALIVE_MASK
SettingsComponent.ShouldRenderMask = SHOULD_RENDER_MASK
SettingsComponent.HasOopMask = HAS_OOP_MASK
-- drawn only when both of these are set
SettingsComponent.RenderMask = bit32.bor(ALIVE_MASK, SHOULD_RENDER_MASK)
SettingsComponent.ShapeIdBitOffset = SHAPE_ID_BIT_OFFSET
SettingsComponent.MaxShapeId = MAX_SHAPE_ID

local function ReadRaw(Id: number, BitfieldBuffer: buffer): number
	return buffer.readu32(BitfieldBuffer, (Id - 1) * SettingsStride)
end

local function WriteRaw(Id: number, BitfieldBuffer: buffer, Value: number)
	buffer.writeu32(BitfieldBuffer, (Id - 1) * SettingsStride, Value)
end

-- writes bits 0 to 21 only, the oop link already in the slot stays
-- use ClearSettings to actually free a slot
function SettingsComponent.WriteSettings(Id: number, BitfieldBuffer: buffer, Bitfield: number?)
	local Flags = bit32.band(Bitfield or DEFAULT_SETTINGS, FLAGS_MASK)
	local Kept = bit32.band(ReadRaw(Id, BitfieldBuffer), OOP_LINK_MASK)

	-- only WriteOopId is allowed to touch the has oop bit
	Flags = bit32.band(Flags, bit32.bnot(HAS_OOP_MASK))

	WriteRaw(Id, BitfieldBuffer, bit32.bor(Flags, Kept))
end

function SettingsComponent.ReadSettings(Id: number, BitfieldBuffer: buffer): number
	return ReadRaw(Id, BitfieldBuffer)
end

-- zeroes everything, alive bit included
function SettingsComponent.ClearSettings(Id: number, BitfieldBuffer: buffer)
	WriteRaw(Id, BitfieldBuffer, 0)
end

function SettingsComponent.IsAlive(Id: number, BitfieldBuffer: buffer): boolean
	return bit32.band(ReadRaw(Id, BitfieldBuffer), ALIVE_MASK) ~= 0
end

function SettingsComponent.ShouldRender(Id: number, BitfieldBuffer: buffer): boolean
	local Raw = ReadRaw(Id, BitfieldBuffer)
	return bit32.band(Raw, SettingsComponent.RenderMask) == SettingsComponent.RenderMask
end

function SettingsComponent.SetShouldRender(Id: number, BitfieldBuffer: buffer, Value: boolean)
	local Raw = ReadRaw(Id, BitfieldBuffer)
	if Value then
		Raw = bit32.bor(Raw, SHOULD_RENDER_MASK)
	else
		Raw = bit32.band(Raw, bit32.bnot(SHOULD_RENDER_MASK))
	end
	WriteRaw(Id, BitfieldBuffer, Raw)
end

function SettingsComponent.HasOopObject(Id: number, BitfieldBuffer: buffer): boolean
	return bit32.band(ReadRaw(Id, BitfieldBuffer), HAS_OOP_MASK) ~= 0
end

function SettingsComponent.WriteShapeId(Id: number, BitfieldBuffer: buffer, ShapeId: number)
	assert(
		ShapeId >= 0 and ShapeId <= MAX_SHAPE_ID and ShapeId % 1 == 0,
		"ShapeId has to be a whole number from 0 to " .. MAX_SHAPE_ID
	)

	local Updated = bit32.replace(ReadRaw(Id, BitfieldBuffer), ShapeId, SHAPE_ID_BIT_OFFSET, SHAPE_ID_BIT_COUNT)
	WriteRaw(Id, BitfieldBuffer, Updated)
end

function SettingsComponent.ReadShapeId(Id: number, BitfieldBuffer: buffer): number
	return bit32.extract(ReadRaw(Id, BitfieldBuffer), SHAPE_ID_BIT_OFFSET, SHAPE_ID_BIT_COUNT)
end

-- oop id 0 means no oop object, so it clears the has oop bit too
function SettingsComponent.WriteOopId(Id: number, BitfieldBuffer: buffer, OopId: number)
	assert(OopId >= 0 and OopId <= MaxOopObjects, "OopId doesn't fit in the 10 bits")

	local Updated = bit32.replace(ReadRaw(Id, BitfieldBuffer), OopId, OopIdBitOffset, OopIdBitCount)
	if OopId ~= 0 then
		Updated = bit32.bor(Updated, HAS_OOP_MASK)
	else
		Updated = bit32.band(Updated, bit32.bnot(HAS_OOP_MASK))
	end

	WriteRaw(Id, BitfieldBuffer, Updated)
end

-- gives 0 if the has oop bit isn't set
function SettingsComponent.ReadOopId(Id: number, BitfieldBuffer: buffer): number
	local Raw = ReadRaw(Id, BitfieldBuffer)
	if bit32.band(Raw, HAS_OOP_MASK) == 0 then
		return 0
	end

	return bit32.extract(Raw, OopIdBitOffset, OopIdBitCount)
end

return SettingsComponent