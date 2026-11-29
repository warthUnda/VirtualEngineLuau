--!strict
--!native
--!optimize 2

--[=[
	@class OopLinkerFacade
	Gameplay-facing facade over `Shared.SubSystems.OopLinker` unifying ECS-to-OOP
	linking, standalone OOP slot registration/release, and prototype `:IsA` checks.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const OopLinkerFolder = SharedFolder:WaitForChild("SubSystems"):WaitForChild("OopLinker")

-- Libraries --
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const OopLinkerSystem = require(OopLinkerFolder)
const OopLinkerHelper = require(OopLinkerFolder:WaitForChild("OopLinkerHelper"))
const OopListModule = require(OopLinkerFolder:WaitForChild("OopList"))

-- Configs --
const MAX_OOP_OBJECTS = OopListModule.MaxOopObjects :: number

export type OopLinker = OopLinkerSystem.OopLinker
export type OopPoolState = OopListModule.OopPoolState

-- Tables --
local OopLinker = {}

-- Functions --

-- ============================================================================
-- 1. CONSTRUCTOR & LIFECYCLE
-- ============================================================================

--[=[
	Constructs an `OopLinker` bound to `EcsStorage` (pass `IsolatedPool = true` in tests).

	@param EcsStorage EcsTypes.EcsStorageTable? -- Optional ECS storage table to bind.
	@param IsolatedPool boolean? -- True to allocate an isolated OOP slot pool.
	@return OopLinker -- Newly constructed linker instance.
]=]
function OopLinker.New(EcsStorage: EcsTypes.EcsStorageTable?, IsolatedPool: boolean?): OopLinker
	return OopLinkerSystem.new(EcsStorage, IsolatedPool)
end

--[=[
	Disconnects lifecycle listeners and detaches `Linker` from its ECS storage.

	@param Linker OopLinker -- Target linker instance.
]=]
function OopLinker.Destroy(Linker: OopLinker)
	Linker:Destroy()
end

--[=[
	Subscribes `Linker` to an entity-freed signal so destroyed ECS entities release OOP slots.

	@param Linker OopLinker -- Target linker instance.
	@param Signal any -- GoodSignal or RBXScriptSignal emitting `(EntityId)`.
]=]
function OopLinker.ConnectEntityFreed(Linker: OopLinker, Signal: any)
	Linker:ConnectEntityFreed(Signal)
end

-- ============================================================================
-- 2. LINKING, STANDALONE REGISTRATION & QUERIES
-- ============================================================================

--[=[
	Binds `OopObject` to a live ECS `EntityId`.

	@param Linker OopLinker -- Target linker instance.
	@param OopObject any -- OOP table to link.
	@param EntityId number -- 1-based live ECS entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable? -- Optional ECS storage override.
	@return number? -- Assigned `OopId`, or `nil` on failure.
]=]
function OopLinker.LinkToEntity(
	Linker: OopLinker,
	OopObject: any,
	EntityId: number,
	EcsStorage: EcsTypes.EcsStorageTable?
): number?
	return Linker:AddOopObjectToEcs(OopObject, EntityId, EcsStorage)
end

--[=[
	Registers a standalone OOP object (e.g. `SpriteGameObject` or `EnemyGameObject`) without an ECS slot.

	@param Linker OopLinker -- Target linker instance.
	@param OopObject any -- OOP table to register.
	@return number? -- Assigned `OopId`, or `nil` if pool is full.
]=]
function OopLinker.AddStandalone(Linker: OopLinker, OopObject: any): number?
	return Linker:AddStandaloneOopObject(OopObject)
end

--[=[
	Binds `OopObject` at an explicit `OopId` (such as replicated server-assigned IDs).

	@param Linker OopLinker -- Target linker instance.
	@param OopId number -- Explicit 1-based OOP slot ID.
	@param OopObject any -- OOP object table.
	@param EntityId number? -- Optional 1-based ECS entity ID to bind.
	@param EcsStorage EcsTypes.EcsStorageTable? -- Optional ECS storage override.
	@return boolean -- True when stored cleanly.
]=]
function OopLinker.SetAtId(
	Linker: OopLinker,
	OopId: number,
	OopObject: any,
	EntityId: number?,
	EcsStorage: EcsTypes.EcsStorageTable?
): boolean
	return Linker:SetOopObjectAtId(OopId, OopObject, EntityId, EcsStorage)
end

--[=[
	Returns the OOP object linked to `EntityId`, or `nil` when unlinked.

	@param Linker OopLinker -- Target linker instance.
	@param EntityId number -- 1-based ECS entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable? -- Optional ECS storage override.
	@return any -- Linked OOP object, or `nil`.
]=]
function OopLinker.GetFromEntity(Linker: OopLinker, EntityId: number, EcsStorage: EcsTypes.EcsStorageTable?): any
	return Linker:GetOopObjectFromEcs(EntityId, EcsStorage)
end

--[=[
	Returns the 1-based ECS `EntityId` linked to `OopId` (`0` when standalone or invalid).

	@param Linker OopLinker -- Target linker instance.
	@param OopId number -- 1-based OOP slot ID.
	@return number -- Bound `EntityId`, or `0`.
]=]
function OopLinker.GetEntityId(Linker: OopLinker, OopId: number): number
	return Linker:GetEntityIdFromOopId(OopId)
end

--[=[
	Unlinks and recycles the OOP slot attached to `EntityId`.

	@param Linker OopLinker -- Target linker instance.
	@param EntityId number -- 1-based ECS entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable? -- Optional ECS storage override.
	@return boolean -- True when an OOP link was removed.
]=]
function OopLinker.UnlinkEntity(Linker: OopLinker, EntityId: number, EcsStorage: EcsTypes.EcsStorageTable?): boolean
	return Linker:RemoveOopObjectFromEcs(EntityId, EcsStorage)
end

--[=[
	Releases a standalone OOP object or explicit `OopId` back into `Linker`'s pool
	without exposing internal `Pool` / `OopLinkerHelper` plumbing to gameplay callers.

	@param Linker OopLinker -- Target linker instance.
	@param OopObjectOrId any -- OOP table carrying `.OopId` or numeric `OopId`.
	@return boolean -- True when a valid slot was released.
]=]
function OopLinker.ReleaseStandalone(Linker: OopLinker, OopObjectOrId: any): boolean
	if type(OopObjectOrId) == "number" then
		if OopObjectOrId < 1 or OopObjectOrId > MAX_OOP_OBJECTS or OopObjectOrId % 1 ~= 0 then
			return false
		end
		OopLinkerHelper.ReleaseOopId(Linker.Pool, OopObjectOrId)
		return true
	end

	if type(OopObjectOrId) ~= "table" then
		return false
	end

	const ObjRecord = OopObjectOrId :: { [string]: any }
	const OopId = ObjRecord.OopId
	if type(OopId) ~= "number" or OopId < 1 or OopId > MAX_OOP_OBJECTS or OopId % 1 ~= 0 then
		return false
	end

	OopLinkerHelper.ReleaseOopId(Linker.Pool, OopId)
	ObjRecord.OopId = nil
	return true
end

--[=[
	Checks prototype-chain class compatibility between `ObjectA` and `ObjectB`.

	@param Linker OopLinker -- Target linker instance.
	@param ObjectA any -- Entity ID, object table, or class string.
	@param ObjectB any -- Target entity ID, object table, or class string.
	@param EcsStorage EcsTypes.EcsStorageTable? -- Optional ECS storage override.
	@return boolean -- True when `ObjectA` matches or inherits from `ObjectB`.
]=]
function OopLinker.IsA(
	Linker: OopLinker,
	ObjectA: any,
	ObjectB: any,
	EcsStorage: EcsTypes.EcsStorageTable?
): boolean
	return Linker:IsA(ObjectA, ObjectB, EcsStorage)
end

--[=[
	Returns the active `OopList` array for `Linker` (or the shared global `OopList`).

	@param Linker OopLinker? -- Optional linker instance.
	@return { any } -- OOP object table indexed by `OopId`.
]=]
function OopLinker.GetOopList(Linker: OopLinker?): { any }
	if Linker ~= nil then
		return Linker.OopList
	end
	return OopListModule.OopList
end

return OopLinker
