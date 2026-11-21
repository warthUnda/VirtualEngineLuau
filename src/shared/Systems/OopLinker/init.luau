-- oop linker module
-- links OOP object instances to ECS entity slots via a 10-bit ID in Settings

local EcsConfigs = require(game.ReplicatedStorage.Shared.Configs.EcsConfigs)
local EcsTypes = require(game.ReplicatedStorage.Shared.Types.EcsTypes)
local ComponentLibrary = require(game.ReplicatedStorage.Shared.Systems.Ecs.ComponentLibrary)
local OopList = require(script.OopList)

local MaxOopObjects = EcsConfigs.MaxOopObjects
local MaxEntities = EcsConfigs.MaxEntities
local SettingsStride = EcsConfigs.SettingsStride

-- bits 0..21 are the settings flags, the oop id lives above them (bits 22..31)
local SettingsFlagsMask = bit32.lshift(1, EcsConfigs.OopIdBitOffset) - 1

local NextOopId = 1
local FreeOopIds: { number } = {}

local OopLinker = {}
OopLinker.__index = OopLinker

export type OopLinker = typeof(setmetatable(
	{} :: {
		ClassName: string,
		EcsStorage: EcsTypes.EcsStorageTable?,
		OopList: { any },
		FreedConnection: any?,
	},
	OopLinker
))

-- a live entity always has some settings flag set (DEFAULT_SETTINGS has bit 0), and a freed or never used
-- slot has all of them at 0. we look at the flags only, because the oop id bits alone don't make it alive
local function IsEntityAlive(EntityId: number, Storage: EcsTypes.EcsStorageTable): boolean
	local Raw = buffer.readu32(Storage.Settings :: buffer, (EntityId - 1) * SettingsStride)
	return bit32.band(Raw, SettingsFlagsMask) ~= 0
end

local function AllocateOopId(): number?
	if #FreeOopIds > 0 then
		return table.remove(FreeOopIds) :: number
	end

	if NextOopId > MaxOopObjects then
		return nil
	end

	local Id = NextOopId
	NextOopId += 1
	return Id
end

function OopLinker.new(EcsStorage: EcsTypes.EcsStorageTable?): OopLinker
	local self = setmetatable({
		ClassName = "OopLinker",
		EcsStorage = EcsStorage,
		OopList = OopList.OopList,
	}, OopLinker)

	return self
end

function OopLinker:AddOopObjectToEcs(
	OopObject: any,
	EntityId: number,
	EcsStorage: EcsTypes.EcsStorageTable?
): number?
	local Storage = EcsStorage or self.EcsStorage
	if not Storage or OopObject == nil then
		return nil
	end

	if EntityId < 1 or EntityId > MaxEntities then
		warn("[OopLinker] EntityId out of range:", EntityId)
		return nil
	end

	-- without this, writing the oop id into a dead slot makes Settings non zero and the renderer draws it again
	if not IsEntityAlive(EntityId, Storage) then
		warn("[OopLinker] EntityId is not alive:", EntityId)
		return nil
	end

	local ExistingOopId = ComponentLibrary.GetOopId(EntityId, Storage)
	if ExistingOopId ~= 0 then
		OopList.OopList[ExistingOopId] = OopObject
		return ExistingOopId
	end

	local OopId = AllocateOopId()
	if not OopId then
		warn("[OopLinker] Maximum OOP object limit reached:", MaxOopObjects)
		return nil
	end

	OopList.OopList[OopId] = OopObject
	ComponentLibrary.SetOopId(OopId, EntityId, Storage)

	return OopId
end

function OopLinker:GetOopObjectFromEcs(EntityId: number, EcsStorage: EcsTypes.EcsStorageTable?): any
	local Storage = EcsStorage or self.EcsStorage
	if not Storage or EntityId < 1 or EntityId > MaxEntities then
		return nil
	end

	local OopId = ComponentLibrary.GetOopId(EntityId, Storage)
	if OopId == 0 then
		return nil
	end

	return OopList.OopList[OopId]
end

function OopLinker:RemoveOopObjectFromEcs(EntityId: number, EcsStorage: EcsTypes.EcsStorageTable?): boolean
	local Storage = EcsStorage or self.EcsStorage
	if not Storage or EntityId < 1 or EntityId > MaxEntities then
		return false
	end

	local OopId = ComponentLibrary.GetOopId(EntityId, Storage)
	if OopId == 0 then
		return false
	end

	OopList.OopList[OopId] = nil
	ComponentLibrary.SetOopId(0, EntityId, Storage)
	table.insert(FreeOopIds, OopId)

	return true
end

-- turns whatever IsA was given into a class name, or nil if it can't
--   string -> already a class name, used as is
--   number -> an entity id, so we look up the object linked to it
--   table  -> an oop object, we read its ClassName
local function ResolveClassName(
	Linker: OopLinker,
	Value: any,
	EcsStorage: EcsTypes.EcsStorageTable?
): string?
	if type(Value) == "string" then
		return Value
	end

	local Object = Value
	if type(Value) == "number" then
		Object = Linker:GetOopObjectFromEcs(Value, EcsStorage)
	end

	if type(Object) ~= "table" then
		return nil
	end

	local ClassName = Object.ClassName
	if type(ClassName) ~= "string" then
		return nil
	end

	return ClassName
end

function OopLinker:IsA(ObjectA: any, ObjectB: any, EcsStorage: EcsTypes.EcsStorageTable?): boolean
	local ClassNameA = ResolveClassName(self, ObjectA, EcsStorage)
	local ClassNameB = ResolveClassName(self, ObjectB, EcsStorage)

	if ClassNameA == nil or ClassNameB == nil then
		return false
	end

	return ClassNameA == ClassNameB
end

-- hook this up to EcsStorage.EntityFreed so an entity that gets freed gives its oop slot back
-- (without it the object stays in OopList forever and the 1023 slots slowly run out)
function OopLinker:ConnectEntityFreed(Signal: any)
	if self.FreedConnection then
		self.FreedConnection:Disconnect()
	end

	self.FreedConnection = Signal:Connect(function(EntityId: number)
		self:RemoveOopObjectFromEcs(EntityId)
	end)
end

function OopLinker:Destroy()
	if self.FreedConnection then
		self.FreedConnection:Disconnect()
		self.FreedConnection = nil
	end

	self.EcsStorage = nil
end

return OopLinker