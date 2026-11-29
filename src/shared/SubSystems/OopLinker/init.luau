--!strict
--!native
--!optimize 2

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Libraries --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const EcsConfigs = require(SharedFolder:WaitForChild("Configs"):WaitForChild("EcsConfigs"))
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const ComponentLibrary = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Ecs"):WaitForChild("ComponentLibrary"))
const OopListModule = require(script:WaitForChild("OopList"))
const OopLinkerHelper = require(script:WaitForChild("OopLinkerHelper"))

-- Configs --
const SETTINGS_STRIDE = EcsConfigs.SettingsStride :: number
const MAX_OOP_OBJECTS = OopListModule.MaxOopObjects :: number
const DEFAULT_MAX_ENTITIES = EcsConfigs.MaxEntities :: number

-- Tables --
local OopLinker = {}
OopLinker.__index = OopLinker

export type OopLinker = typeof(setmetatable(
	{} :: {
		ClassName: string,
		EcsStorage: EcsTypes.EcsStorageTable?,
		OopList: { any },
		Pool: OopListModule.OopPoolState,
		FreedConnection: any?,
	},
	OopLinker
))

-- Functions --

-- ============================================================================
-- 1. CONSTRUCTOR & LIFECYCLE
-- ============================================================================

--[=[
	Creates an `OopLinker` bound to `EcsStorage` (sharing `OopList` unless `IsolatedPool == true`).

	@param EcsStorage EcsTypes.EcsStorageTable? -- Optional ECS storage table to bind.
	@param IsolatedPool boolean? -- True in unit tests to allocate a private OOP slot pool.
	@return OopLinker -- Constructed linker instance.
]=]
function OopLinker.new(EcsStorage: EcsTypes.EcsStorageTable?, IsolatedPool: boolean?): OopLinker
	const Pool = if IsolatedPool == true then OopListModule.CreatePool() else OopListModule.SharedPool
	const Self = setmetatable({
		ClassName = "OopLinker",
		EcsStorage = EcsStorage,
		OopList = Pool.OopList,
		Pool = Pool,
		FreedConnection = nil :: any?,
	}, OopLinker)

	if EcsStorage then
		EcsStorage.OopLinker = Self
	end

	return Self
end

-- ============================================================================
-- 2. REGISTRATION, EXPLICIT ID BINDING & O(1) REVERSE LOOKUPS
-- ============================================================================

--[=[
	Binds `OopObject` to a live `EntityId` and records its `O(1)` reverse lookup entry.

	@param OopObject any -- Lua object/table to attach.
	@param EntityId number -- 1-based live ECS entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable? -- Optional storage override.
	@return number? -- Assigned `OopId` in `[1, MaxOopObjects]`, or `nil` on failure.
]=]
function OopLinker:AddOopObjectToEcs(
	OopObject: any,
	EntityId: number,
	EcsStorage: EcsTypes.EcsStorageTable?
): number?
	const Storage = EcsStorage or self.EcsStorage
	if not Storage or OopObject == nil then
		return nil
	end

	const Capacity = math.max(DEFAULT_MAX_ENTITIES, buffer.len(Storage.Settings) // SETTINGS_STRIDE)
	if EntityId < 1 or EntityId > Capacity then
		warn("[OopLinker] EntityId out of range:", EntityId)
		return nil
	end

	if not ComponentLibrary.IsAlive(EntityId, Storage) then
		warn("[OopLinker] EntityId is not alive:", EntityId)
		return nil
	end

	const Pool = self.Pool
	const ExistingOopId = ComponentLibrary.GetOopId(EntityId, Storage)
	if ExistingOopId ~= 0 then
		Pool.OopList[ExistingOopId] = OopObject
		buffer.writeu32(Pool.EntityIdByOopId, ExistingOopId * 4, EntityId)
		if type(OopObject) == "table" then
			const ObjRecord = OopObject :: { [string]: any }
			ObjRecord.OopId = ExistingOopId
			ObjRecord.EntityId = EntityId
		end
		return ExistingOopId
	end

	const OopId = OopLinkerHelper.AllocateOopId(Pool)
	if not OopId then
		warn("[OopLinker] Maximum OOP object limit reached:", MAX_OOP_OBJECTS)
		return nil
	end

	Pool.OopList[OopId] = OopObject
	buffer.writeu32(Pool.EntityIdByOopId, OopId * 4, EntityId)
	ComponentLibrary.SetOopId(OopId, EntityId, Storage)
	if type(OopObject) == "table" then
		const ObjRecord = OopObject :: { [string]: any }
		ObjRecord.OopId = OopId
		ObjRecord.EntityId = EntityId
	end

	return OopId
end

--[=[
	Registers a standalone OOP object (such as an unattached `SpriteGameObject`) without an ECS slot.

	@param OopObject any -- Lua object/table to register.
	@return number? -- Assigned `OopId` in `[1, MaxOopObjects]`, or `nil` if full.
]=]
function OopLinker:AddStandaloneOopObject(OopObject: any): number?
	if OopObject == nil then
		return nil
	end

	const Pool = self.Pool
	const OopId = OopLinkerHelper.AllocateOopId(Pool)
	if not OopId then
		warn("[OopLinker] Maximum OOP object limit reached:", MAX_OOP_OBJECTS)
		return nil
	end

	Pool.OopList[OopId] = OopObject
	buffer.writeu32(Pool.EntityIdByOopId, OopId * 4, 0)
	if type(OopObject) == "table" then
		const ObjRecord = OopObject :: { [string]: any }
		ObjRecord.OopId = OopId
	end

	return OopId
end

--[=[
	Assigns `OopObject` at an explicit `OopId` (e.g., from network replication) while protecting free-list integrity (`RT-ECS-02`).

	@param OopId number -- Explicit 1-based OOP slot ID (`1..MaxOopObjects`).
	@param OopObject any -- Lua object/table to store.
	@param EntityId number? -- Optional 1-based ECS entity ID to link.
	@param EcsStorage EcsTypes.EcsStorageTable? -- Optional storage override.
	@return boolean -- True when stored cleanly.
]=]
function OopLinker:SetOopObjectAtId(
	OopId: number,
	OopObject: any,
	EntityId: number?,
	EcsStorage: EcsTypes.EcsStorageTable?
): boolean
	if OopObject == nil or OopId ~= OopId or OopId < 1 or OopId > MAX_OOP_OBJECTS or OopId % 1 ~= 0 then
		return false
	end

	const Pool = self.Pool
	buffer.writeu8(Pool.AllocatedFlags, OopId, 1)
	Pool.OopList[OopId] = OopObject

	const LinkedEntityId = if EntityId and EntityId >= 1 then math.floor(EntityId) else 0
	buffer.writeu32(Pool.EntityIdByOopId, OopId * 4, LinkedEntityId)

	const Storage = EcsStorage or self.EcsStorage
	if Storage and LinkedEntityId >= 1 and ComponentLibrary.IsAlive(LinkedEntityId, Storage) then
		ComponentLibrary.SetOopId(OopId, LinkedEntityId, Storage)
	end

	if type(OopObject) == "table" then
		const ObjRecord = OopObject :: { [string]: any }
		ObjRecord.OopId = OopId
		if LinkedEntityId >= 1 then
			ObjRecord.EntityId = LinkedEntityId
		end
	end

	return true
end

--[=[
	Returns the OOP object linked to `EntityId`, or `nil` if unlinked.

	@param EntityId number -- 1-based ECS entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable? -- Optional storage override.
	@return any -- Linked OOP object or `nil`.
]=]
function OopLinker:GetOopObjectFromEcs(EntityId: number, EcsStorage: EcsTypes.EcsStorageTable?): any
	const Storage = EcsStorage or self.EcsStorage
	if not Storage or EntityId < 1 then
		return nil
	end
	const Capacity = math.max(DEFAULT_MAX_ENTITIES, buffer.len(Storage.Settings) // SETTINGS_STRIDE)
	if EntityId > Capacity then
		return nil
	end

	const OopId = ComponentLibrary.GetOopId(EntityId, Storage)
	if OopId == 0 then
		return nil
	end
	return self.Pool.OopList[OopId]
end

--[=[
	Returns the 1-based `EntityId` bound to `OopId` in `O(1)` time (`0` when unlinked or invalid).

	@param OopId number -- 1-based OOP slot ID.
	@return number -- Bound 1-based `EntityId`, or `0`.
]=]
function OopLinker:GetEntityIdFromOopId(OopId: number): number
	if OopId ~= OopId or OopId < 1 or OopId > MAX_OOP_OBJECTS then
		return 0
	end
	return buffer.readu32(self.Pool.EntityIdByOopId, math.floor(OopId) * 4)
end

--[=[
	Unlinks and recycles the OOP object attached to `EntityId`.

	@param EntityId number -- 1-based ECS entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable? -- Optional storage override.
	@return boolean -- True when an OOP link was removed.
]=]
function OopLinker:RemoveOopObjectFromEcs(EntityId: number, EcsStorage: EcsTypes.EcsStorageTable?): boolean
	const Storage = EcsStorage or self.EcsStorage
	if not Storage or EntityId < 1 then
		return false
	end
	const Capacity = math.max(DEFAULT_MAX_ENTITIES, buffer.len(Storage.Settings) // SETTINGS_STRIDE)
	if EntityId > Capacity then
		return false
	end

	const OopId = ComponentLibrary.GetOopId(EntityId, Storage)
	if OopId == 0 then
		return false
	end

	ComponentLibrary.SetOopId(0, EntityId, Storage)
	OopLinkerHelper.ReleaseOopId(self.Pool, OopId)
	return true
end

--[=[
	Checks class compatibility, supporting prototype-chain `:IsA(...)` on `GameObject` subclasses.

	@param ObjectA any -- Entity ID, object table, or class string.
	@param ObjectB any -- Target entity ID, object table, or class string.
	@param EcsStorage EcsTypes.EcsStorageTable? -- Optional storage override.
	@return boolean -- True when `ObjectA` matches or inherits from `ObjectB`.
]=]
function OopLinker:IsA(ObjectA: any, ObjectB: any, EcsStorage: EcsTypes.EcsStorageTable?): boolean
	const ResolvedA: any, ClassNameA: string? = OopLinkerHelper.ResolveObjectAndClass(self, ObjectA, EcsStorage)
	const _: any, ClassNameB: string? = OopLinkerHelper.ResolveObjectAndClass(self, ObjectB, EcsStorage)
	if ClassNameB == nil then
		return false
	end
	if type(ResolvedA) == "table" and type(ResolvedA.IsA) == "function" then
		return ResolvedA:IsA(ClassNameB) == true
	end
	if ClassNameA == nil then
		return false
	end
	return ClassNameA == ClassNameB
end

--[=[
	Connects a signal emitting `(EntityId)` so freed ECS entities automatically release OOP slots.

	@param Signal any -- GoodSignal or RBXScriptSignal-compatible event.
]=]
function OopLinker:ConnectEntityFreed(Signal: any)
	if self.FreedConnection then
		self.FreedConnection:Disconnect()
	end
	self.FreedConnection = Signal:Connect(function(EntityId: number)
		self:RemoveOopObjectFromEcs(EntityId)
	end)
end

--[=[
	Disconnects lifecycle listeners and detaches from `EcsStorage`.
]=]
function OopLinker:Destroy()
	if self.FreedConnection then
		self.FreedConnection:Disconnect()
		self.FreedConnection = nil
	end
	if self.EcsStorage and self.EcsStorage.OopLinker == self then
		self.EcsStorage.OopLinker = nil
	end
	self.EcsStorage = nil
end

return OopLinker
