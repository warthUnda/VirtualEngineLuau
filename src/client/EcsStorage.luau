--!strict
--!native
--!optimize 2

--[=[
	@class EcsStorage
	Client-side workspace-to-ECS synchronization, generational entity handles,
	and contiguous buffer storage management.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")

-- Libraries --
const EcsConfigs = require(SharedFolder:WaitForChild("Configs"):WaitForChild("EcsConfigs"))
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const SettingsComponent = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Ecs"))
const EcsBitfieldHelper = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Ecs"):WaitForChild("EcsBitfieldHelper"))
const ComponentLibrary = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Ecs"):WaitForChild("ComponentLibrary"))
const GoodSignal = require(ReplicatedStorage:WaitForChild("Packages"):WaitForChild("GoodSignal"))
const EcsStorageHelper = require(script.Parent:WaitForChild("EcsStorageHelper"))

-- Configs --
const MAX_ENTITIES = EcsConfigs.MaxEntities :: number
const SETTINGS_STRIDE = EcsConfigs.SettingsStride :: number
const VISUAL_STRIDE = EcsConfigs.VisualStride :: number
const POSITION_STRIDE = EcsConfigs.PositionStride :: number
const ORIENTATION_STRIDE = EcsConfigs.OrientationStride :: number
const DIRECTION_STRIDE = EcsConfigs.DirectionStride :: number
const SIZE_STRIDE = EcsConfigs.SizeStride :: number

export type EntityHandle = {
	Id: number,
	Generation: number,
}

-- Variables --
local CurrentEntityCount = 0 :: number
local ActiveCount = 0 :: number
local FreeCount = 0 :: number
local HasWarnedFull = false :: boolean

-- Buffers
const SettingsBuffer = buffer.create(SETTINGS_STRIDE * MAX_ENTITIES)
const VisualBuffer = buffer.create(VISUAL_STRIDE * MAX_ENTITIES)
const PositionBuffer = buffer.create(POSITION_STRIDE * MAX_ENTITIES)
const OrientationBuffer = buffer.create(ORIENTATION_STRIDE * MAX_ENTITIES)
const DirectionBuffer = buffer.create(DIRECTION_STRIDE * MAX_ENTITIES)
const SizeBuffer = buffer.create(SIZE_STRIDE * MAX_ENTITIES)
const ActiveFlagsBuffer = buffer.create(MAX_ENTITIES)
const DirtyFlagsBuffer = buffer.create(MAX_ENTITIES)
const VersionBuffer = buffer.create(MAX_ENTITIES * 4)
const FreeSlotsBuffer = buffer.create(MAX_ENTITIES * 4)

-- Tables --
const Generations = table.create(MAX_ENTITIES, 1) :: { number }
const IdToPart = {} :: { [number]: BasePart }
const PartToId = {} :: { [BasePart]: number }
const PartConnections = {} :: { [BasePart]: RBXScriptConnection }

const EcsStorageTable: EcsTypes.EcsStorageTable = {
	Settings = SettingsBuffer,
	Position = PositionBuffer,
	Orientation = OrientationBuffer,
	Direction = DirectionBuffer,
	Size = SizeBuffer,
	Visual = VisualBuffer,
	ActiveFlags = ActiveFlagsBuffer,
	DirtyFlags = DirtyFlagsBuffer,
	VersionBuffer = VersionBuffer,
	FreeSlots = FreeSlotsBuffer,
	FreeCount = 0,
	EntityCount = 0,
	ActiveEntityCount = 0,
	MutationRevision = 0,
	OopLinker = nil,
}

local EcsModule = {}
EcsModule.EntityFreed = GoodSignal.new()

-- Local Functions --
local function FreePartSlot(Part: BasePart)
	const Id = PartToId[Part]
	if not Id then
		return
	end

	EcsModule.EntityFreed:Fire(Id, Generations[Id])

	const Connection = PartConnections[Part]
	if Connection then
		Connection:Disconnect()
		PartConnections[Part] = nil
	end

	EcsStorageHelper.UntrackMovingPart(Id)
	PartToId[Part] = nil
	IdToPart[Id] = nil

	ComponentLibrary.ClearSettings(Id, EcsStorageTable)
	ComponentLibrary.AddSizeComponent(Vector3.zero, Id, EcsStorageTable)
	buffer.writeu8(ActiveFlagsBuffer, Id - 1, 0)
	SettingsComponent.MarkDirty(Id, EcsStorageTable)

	ActiveCount = math.max(0, ActiveCount - 1)
	Generations[Id] += 1
	buffer.writeu32(FreeSlotsBuffer, FreeCount * 4, Id)
	FreeCount += 1

	EcsStorageTable.FreeCount = FreeCount
	EcsStorageTable.ActiveEntityCount = ActiveCount
end

local function RegisterPartInternal(Descendant: Instance, AllowInitialSleep: boolean): boolean
	if Descendant:IsA("Terrain") or not Descendant:IsA("BasePart") then
		return false
	end
	if PartToId[Descendant] or Descendant.Transparency >= 1 or EcsStorageHelper.IsCharacterDescendant(Descendant) then
		return false
	end

	local Id = 0 :: number
	if FreeCount > 0 then
		FreeCount -= 1
		Id = buffer.readu32(FreeSlotsBuffer, FreeCount * 4)
	elseif CurrentEntityCount >= MAX_ENTITIES then
		if not HasWarnedFull then
			HasWarnedFull = true
			warn(
				string.format(
					"[EcsStorage] ECS is full (%d parts). %s and subsequent parts will be skipped.",
					MAX_ENTITIES,
					Descendant:GetFullName()
				)
			)
		end
		return false
	else
		CurrentEntityCount += 1
		Id = CurrentEntityCount
	end

	PartToId[Descendant] = Id
	IdToPart[Id] = Descendant
	PartConnections[Descendant] = Descendant.AncestryChanged:Connect(function(_, NewParent: Instance?)
		if NewParent == nil then
			FreePartSlot(Descendant)
		end
	end)
	ActiveCount += 1

	const Color = Descendant.Color
	const R, G, B = math.round(Color.R * 255), math.round(Color.G * 255), math.round(Color.B * 255)
	const Alpha = math.round((1 - math.clamp(Descendant.Transparency, 0, 1)) * 255)
	const ShapeId: number, ShapeSize: Vector3, BasisMode: number, InitialPos: Vector3, InitialOri: Vector3 =
		EcsStorageHelper.GetShapeLayout(Descendant)
	const TextureId = EcsStorageHelper.ResolvePartTextureId(Descendant)
	const FaceMask = EcsBitfieldHelper.ResolvePartFaceMask(Descendant)
	const CastShadow = EcsBitfieldHelper.ResolvePartCastShadow(Descendant)

	ComponentLibrary.AddSettingsComponent(Id, EcsStorageTable)
	ComponentLibrary.SetShapeId(ShapeId, Id, EcsStorageTable)
	ComponentLibrary.SetTextureId(TextureId, Id, EcsStorageTable)
	ComponentLibrary.SetFaceMask(FaceMask, Id, EcsStorageTable)
	ComponentLibrary.SetCastShadow(CastShadow, Id, EcsStorageTable)
	ComponentLibrary.AddSizeComponent(ShapeSize, Id, EcsStorageTable)
	ComponentLibrary.AddVisualComponent(R, G, B, Id, EcsStorageTable, Alpha)
	EcsStorageHelper.WriteTransformBuffers(
		PositionBuffer, OrientationBuffer, DirectionBuffer, Id, InitialPos, InitialOri, BasisMode, SettingsBuffer
	)

	buffer.writeu8(ActiveFlagsBuffer, Id - 1, 1)
	SettingsComponent.MarkDirty(Id, EcsStorageTable)
	EcsStorageTable.FreeCount = FreeCount
	EcsStorageTable.EntityCount = CurrentEntityCount
	EcsStorageTable.ActiveEntityCount = ActiveCount

	if not Descendant.Anchored then
		EcsStorageHelper.TrackMovingPart(Descendant, Id, BasisMode, InitialPos, InitialOri, AllowInitialSleep)
	end
	return true
end

-- Functions --
-- ============================================================================
-- 1. WORKSPACE REGISTRATION & LIFECYCLE
-- ============================================================================

--[=[
	Clears all ECS buffers and populates entities from `workspace:GetDescendants()`.

	@return number -- Total entity high-water count registered.
]=]
function EcsModule.PopulateStorageFromWorkspace(): number
	for Id in IdToPart do
		EcsModule.EntityFreed:Fire(Id, Generations[Id])
	end
	for _, Connection in PartConnections do
		Connection:Disconnect()
	end
	table.clear(PartConnections)
	table.clear(PartToId)
	table.clear(IdToPart)
	EcsStorageHelper.ClearMovingParts(CurrentEntityCount)

	CurrentEntityCount, ActiveCount, FreeCount = 0, 0, 0
	for Id = 1, MAX_ENTITIES do
		Generations[Id] += 1
	end

	buffer.fill(SettingsBuffer, 0, 0)
	buffer.fill(ActiveFlagsBuffer, 0, 0)
	buffer.fill(DirtyFlagsBuffer, 0, 0)
	EcsStorageTable.FreeCount = 0
	EcsStorageTable.EntityCount = 0
	EcsStorageTable.ActiveEntityCount = 0
	EcsStorageTable.MutationRevision = (EcsStorageTable.MutationRevision or 0) + 1

	for _, Descendant: Instance in ipairs(workspace:GetDescendants()) do
		RegisterPartInternal(Descendant, true)
	end
	return CurrentEntityCount
end

--[=[
	Updates unanchored ECS parts using a two-tier hot/sleep native `Vector3` tracker.
]=]
function EcsModule.UpdateMovingParts()
	EcsStorageHelper.StepMovingParts(EcsStorageTable)
end

--[=[
	Registers a newly added `BasePart` into ECS storage.

	@param Descendant Instance -- Candidate workspace instance.
	@return boolean -- True if registered into an ECS slot.
]=]
function EcsModule.AddPart(Descendant: Instance): boolean
	return RegisterPartInternal(Descendant, false)
end

--[=[
	Advances `EntityCount` to include server-replicated high-water slots.

	@param NewCount number -- Server entity count high-water mark.
]=]
function EcsModule.SyncReplicatedCount(NewCount: number)
	const Clamped = math.clamp(math.floor(NewCount), 0, MAX_ENTITIES)
	if Clamped > CurrentEntityCount then
		CurrentEntityCount = Clamped
	end
	EcsStorageTable.EntityCount = CurrentEntityCount
end

--[=[
	Returns a generational handle for a live 1-based ECS slot.

	@param Id number -- 1-based entity ID.
	@return EntityHandle? -- Handle if live, otherwise `nil`.
]=]
function EcsModule.GetHandle(Id: number): EntityHandle?
	if not IdToPart[Id] then
		return nil
	end
	return { Id = Id, Generation = Generations[Id] }
end

--[=[
	Returns a generational handle for a registered `BasePart`.

	@param Part BasePart -- Registered workspace part.
	@return EntityHandle? -- Handle if live, otherwise `nil`.
]=]
function EcsModule.GetHandleFromPart(Part: BasePart): EntityHandle?
	const Id = PartToId[Part]
	if not Id then
		return nil
	end
	return EcsModule.GetHandle(Id)
end

--[=[
	Checks whether `Handle` still refers to the same live entity generation.

	@param Handle EntityHandle -- Generational entity handle.
	@return boolean -- True if still alive.
]=]
function EcsModule.IsAlive(Handle: EntityHandle): boolean
	const Part = IdToPart[Handle.Id]
	if Part == nil then
		return false
	end
	if Part.Parent == nil then
		FreePartSlot(Part)
		return false
	end
	return Generations[Handle.Id] == Handle.Generation
end

--[=[
	Returns the shared client `EcsStorageTable`.

	@return EcsTypes.EcsStorageTable -- Shared client storage table.
]=]
function EcsModule.GetStorage(): EcsTypes.EcsStorageTable
	return EcsStorageTable
end

--[=[
	Returns the current entity high-water count.

	@return number -- Highest allocated entity ID.
]=]
function EcsModule.GetEntityCount(): number
	return math.max(CurrentEntityCount, (EcsStorageTable.EntityCount or 0) :: number)
end

return EcsModule
