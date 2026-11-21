-- oop linker module
-- links OOP object instances to ECS entity slots via a 10-bit ID in Settings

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

function OopLinker:IsA(ObjectA: any, ObjectB: any, EcsStorage: EcsTypes.EcsStorageTable?): boolean
	local ResolvedA = if type(ObjectA) == "number"
		then self:GetOopObjectFromEcs(ObjectA, EcsStorage)
		else ObjectA
	local ResolvedB = if type(ObjectB) == "number"
		then self:GetOopObjectFromEcs(ObjectB, EcsStorage)
		else ObjectB

	if type(ResolvedA) ~= "table" or type(ResolvedB) ~= "table" then
		return false
	end

	local ClassNameA = ResolvedA.ClassName
	local ClassNameB = ResolvedB.ClassName
	if type(ClassNameA) ~= "string" or type(ClassNameB) ~= "string" then
		return false
	end

	return ClassNameA == ClassNameB
end

function OopLinker:Destroy()
	self.EcsStorage = nil
end

return OopLinker
