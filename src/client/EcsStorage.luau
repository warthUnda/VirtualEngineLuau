--!strict
--!native
--!optimize 2

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Libraries --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const EcsConfigs = require(SharedFolder:WaitForChild("Configs"):WaitForChild("EcsConfigs"))
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const SettingsComponent = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Ecs"))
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
const MovingParts = {} :: { { Part: BasePart, Id: number } }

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
	OopLinker = nil,
}

local EcsModule = {}
EcsModule.EntityFreed = GoodSignal.new()

-- Functions --

-- ============================================================================
-- 1. PART REGISTRATION & REMOVAL
-- ============================================================================

local function freePartSlot(Part: BasePart)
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

local function registerPartInternal(Descendant: Instance): boolean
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
	else
		if CurrentEntityCount >= MAX_ENTITIES then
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
		end
		CurrentEntityCount += 1
		Id = CurrentEntityCount
	end

	PartToId[Descendant] = Id
	IdToPart[Id] = Descendant
	ActiveCount += 1

	const Color = Descendant.Color
	const R = math.round(Color.R * 255)
	const G = math.round(Color.G * 255)
	const B = math.round(Color.B * 255)
	const Alpha = math.round((1 - math.clamp(Descendant.Transparency, 0, 1)) * 255)
	const ShapeId: number, ShapeSize: Vector3, ShapeRight: Vector3, ShapeUp: Vector3, ShapeLook: Vector3 =
		EcsStorageHelper.GetShapeLayout(Descendant)
	const TextureId = EcsStorageHelper.ResolvePartTextureId(Descendant)

	ComponentLibrary.AddSettingsComponent(Id, EcsStorageTable)
	ComponentLibrary.SetShapeId(ShapeId, Id, EcsStorageTable)
	ComponentLibrary.SetTextureId(TextureId, Id, EcsStorageTable)
	ComponentLibrary.AddPositionComponent(Descendant.Position, Id, EcsStorageTable)
	ComponentLibrary.AddOrientationComponent(Descendant.Orientation, Id, EcsStorageTable)
	ComponentLibrary.AddDirectionComponent(ShapeRight, ShapeUp, ShapeLook, Id, EcsStorageTable)
	ComponentLibrary.AddSizeComponent(ShapeSize, Id, EcsStorageTable)
	ComponentLibrary.AddVisualComponent(R, G, B, Id, EcsStorageTable, Alpha)

	buffer.writeu8(ActiveFlagsBuffer, Id - 1, 1)
	SettingsComponent.MarkDirty(Id, EcsStorageTable)
	EcsStorageTable.FreeCount = FreeCount
	EcsStorageTable.EntityCount = CurrentEntityCount
	EcsStorageTable.ActiveEntityCount = ActiveCount

	if not Descendant.Anchored then
		table.insert(MovingParts, { Part = Descendant, Id = Id })
	end

	return true
end

-- ============================================================================
-- 2. PUBLIC WORKSPACE & STORAGE API
-- ============================================================================

--[=[
	Clears client ECS buffers and ingests all visible `BasePart`s from `workspace`.

	@return number -- High-water entity count populated.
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
	table.clear(MovingParts)

	CurrentEntityCount = 0
	ActiveCount = 0
	FreeCount = 0
	for Id = 1, MAX_ENTITIES do
		Generations[Id] += 1
	end

	buffer.fill(SettingsBuffer, 0, 0)
	buffer.fill(ActiveFlagsBuffer, 0, 0)
	buffer.fill(DirtyFlagsBuffer, 0, 0)
	EcsStorageTable.FreeCount = 0
	EcsStorageTable.EntityCount = 0
	EcsStorageTable.ActiveEntityCount = 0

	for _, Descendant: Instance in ipairs(workspace:GetDescendants()) do
		registerPartInternal(Descendant)
	end

	return CurrentEntityCount
end

--[=[
	Synchronizes unanchored workspace `BasePart` transforms into ECS buffers each frame.
]=]
function EcsModule.UpdateMovingParts()
	for Index = #MovingParts, 1, -1 do
		const Entry = MovingParts[Index]
		const Part = Entry.Part
		if PartToId[Part] ~= Entry.Id then
			table.remove(MovingParts, Index)
		elseif Part.Parent == nil then
			freePartSlot(Part)
			table.remove(MovingParts, Index)
		else
			const _: number, _: Vector3, ShapeRight: Vector3, ShapeUp: Vector3, ShapeLook: Vector3 =
				EcsStorageHelper.GetShapeLayout(Part)
			ComponentLibrary.AddPositionComponent(Part.Position, Entry.Id, EcsStorageTable)
			ComponentLibrary.AddOrientationComponent(Part.Orientation, Entry.Id, EcsStorageTable)
			ComponentLibrary.AddDirectionComponent(ShapeRight, ShapeUp, ShapeLook, Entry.Id, EcsStorageTable)
			SettingsComponent.MarkDirty(Entry.Id, EcsStorageTable)
		end
	end
end

--[=[
	Registers a newly added `Instance` if it is a renderable `BasePart`.

	@param Descendant Instance -- Candidate instance.
	@return boolean -- True when registered.
]=]
function EcsModule.AddPart(Descendant: Instance): boolean
	return registerPartInternal(Descendant)
end

--[=[
	Updates high-water entity count when external replication populates `EcsStorageTable`.

	@param NewCount number -- High-water entity slot index.
]=]
function EcsModule.SyncReplicatedCount(NewCount: number)
	const Clamped = math.clamp(math.floor(NewCount), 0, MAX_ENTITIES)
	if Clamped > CurrentEntityCount then
		CurrentEntityCount = Clamped
	end
	EcsStorageTable.EntityCount = CurrentEntityCount
end

--[=[
	Returns a generational `EntityHandle` for a workspace-backed `Id`.

	@param Id number -- 1-based entity ID.
	@return EntityHandle? -- Generational handle or `nil`.
]=]
function EcsModule.GetHandle(Id: number): EntityHandle?
	if not IdToPart[Id] then
		return nil
	end
	return { Id = Id, Generation = Generations[Id] }
end

--[=[
	Returns the generational `EntityHandle` associated with `Part`.

	@param Part BasePart -- Registered workspace part.
	@return EntityHandle? -- Generational handle or `nil`.
]=]
function EcsModule.GetHandleFromPart(Part: BasePart): EntityHandle?
	const Id = PartToId[Part]
	if not Id then
		return nil
	end
	return EcsModule.GetHandle(Id)
end

--[=[
	Checks whether a generational `EntityHandle` still points to the same live part.

	@param Handle EntityHandle -- Handle to validate.
	@return boolean -- True when still alive.
]=]
function EcsModule.IsAlive(Handle: EntityHandle): boolean
	return IdToPart[Handle.Id] ~= nil and Generations[Handle.Id] == Handle.Generation
end

--[=[
	Returns the shared client `EcsStorageTable`.

	@return EcsTypes.EcsStorageTable -- Flat-buffer ECS storage.
]=]
function EcsModule.GetStorage(): EcsTypes.EcsStorageTable
	return EcsStorageTable
end

--[=[
	Returns the current high-water entity slot count.

	@return number -- High-water entity count.
]=]
function EcsModule.GetEntityCount(): number
	return math.max(CurrentEntityCount, (EcsStorageTable.EntityCount or 0) :: number)
end

return EcsModule
