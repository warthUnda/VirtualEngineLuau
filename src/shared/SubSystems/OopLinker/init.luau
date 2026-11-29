-- oop linker
-- links oop objects to ecs entities, bit 2 of Settings says there is one
-- and the id itself sits in bits 22 to 31

local EcsConfigs = require(game.ReplicatedStorage.Shared.Configs.EcsConfigs)
local EcsTypes = require(game.ReplicatedStorage.Shared.Types.EcsTypes)
local ComponentLibrary = require(game.ReplicatedStorage.Shared.Systems.Ecs.ComponentLibrary)
local OopList = require(script.OopList)

local MaxOopObjects = EcsConfigs.MaxOopObjects
local MaxEntities = EcsConfigs.MaxEntities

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

	-- dead slots don't get an oop id
	if not ComponentLibrary.IsAlive(EntityId, Storage) then
		warn("[OopLinker] EntityId is not alive:", EntityId)
		return nil
	end

	-- 0 means nothing is linked yet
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
	ComponentLibrary.SetOopId(OopId, EntityId, Storage) -- sets the has oop bit too

	return OopId
end

function OopLinker:AddStandaloneOopObject(OopObject: any): number?
	if OopObject == nil then
		return nil
	end

	local OopId = AllocateOopId()
	if not OopId then
		warn("[OopLinker] Maximum OOP object limit reached:", MaxOopObjects)
		return nil
	end

	OopList.OopList[OopId] = OopObject
	if type(OopObject) == "table" then
		OopObject.OopId = OopId
	end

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
	ComponentLibrary.SetOopId(0, EntityId, Storage) -- clears the has oop bit too
	table.insert(FreeOopIds, OopId)

	return true
end

-- gets a class name out of whatever IsA was given
-- string = already a class name
-- number = entity id, we look up its oop object
-- table  = oop object, we read its ClassName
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

-- connect this to EcsStorage.EntityFreed so freed entities give their oop slot back
-- otherwise the 1023 slots slowly run out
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