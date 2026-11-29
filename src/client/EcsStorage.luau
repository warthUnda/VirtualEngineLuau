-- runs once
local EcsConfigs = require(game.ReplicatedStorage.Shared.Configs.EcsConfigs)
local EcsTypes = require(game.ReplicatedStorage.Shared.Types.EcsTypes)
local GoodSignal = require(game.ReplicatedStorage.Packages.GoodSignal)

local MaxEntities = EcsConfigs.MaxEntities
local SettingsStride = EcsConfigs.SettingsStride
local VisualStride = EcsConfigs.VisualStride
local PositionStride = EcsConfigs.PositionStride
local OrientationStride = EcsConfigs.OrientationStride
local DirectionStride = EcsConfigs.DirectionStride
local SizeStride = EcsConfigs.SizeStride

local SettingsBuffer = buffer.create(SettingsStride * MaxEntities)
local VisualBuffer = buffer.create(VisualStride * MaxEntities)
local PositionBuffer = buffer.create(PositionStride * MaxEntities)
local OrientationBuffer = buffer.create(OrientationStride * MaxEntities)
local DirectionBuffer = buffer.create(DirectionStride * MaxEntities)
local SizeBuffer = buffer.create(SizeStride * MaxEntities)

local EcsStorageTable: EcsTypes.EcsStorageTable = {
	Settings = SettingsBuffer,
	Position = PositionBuffer,
	Orientation = OrientationBuffer,
	Direction = DirectionBuffer,
	Size = SizeBuffer,
	Visual = VisualBuffer,
}

local EcsModule = {} -- runs everytime the module is required

-- fires (Id, Generation) right before an entity gets wiped so listeners can still read it
-- the oop linker uses this to give its oop slot back
EcsModule.EntityFreed = GoodSignal.new()

local ComponentLibrary = require(game.ReplicatedStorage.Shared.Systems.Ecs.ComponentLibrary)
local VerticeFile = require(game.ReplicatedStorage.Shared.Systems.Render.Core.VerticeFile)

-- the engine's shape ids, looked up by name so they can't drift from VerticeFile
local SHAPE_CUBE = VerticeFile.ShapeToId.Cube
local SHAPE_SPHERE = VerticeFile.ShapeToId.Sphere
local SHAPE_CYLINDER = VerticeFile.ShapeToId.Cylinder
local SHAPE_WEDGE = VerticeFile.ShapeToId.Triangle

-- id + the generation it had when we gave it out
-- if the generation doesn't match anymore the id got reused and the handle is stale
export type EntityHandle = {
	Id: number,
	Generation: number,
}

local CurrentEntityCount = 0 -- highest id we ever gave out

-- freed ids we can hand out again
local FreeIds: { number } = {}

-- goes up every time an id gets freed (and on every repopulate)
-- starts at 1 so a handle never has generation 0
local Generations: { number } = table.create(MaxEntities, 1)

-- only alive ids are in these
local IdToPart: { [number]: BasePart } = {}
local PartToId: { [BasePart]: number } = {}
local PartConnections: { [BasePart]: RBXScriptConnection } = {}

-- parts that can move, refreshed every frame
local MovingParts: { { Part: BasePart, Id: number } } = {}

-- so the "storage is full" warning only prints once
local HasWarnedFull = false

-- works out which engine shape a part is, and hands back the size and the three axes arranged the
-- way that shape expects them.
--  * block (and anything we have no shape for yet, like meshes) = cube, nothing changes
--  * ball = sphere, nothing changes
--  * cylinder: Roblox lays a cylinder along its X axis, the engine's cylinder stands up along Y, so
--    X and Y swap places (and Look flips so the axes stay right handed)
--  * wedge: the engine's tall wall is on local +Z, Roblox's is at the back (-Look), so the part is
--    turned half a turn around Y
local function GetShapeLayout(Part: BasePart): (number, Vector3, Vector3, Vector3, Vector3)
	local CFrameValue = Part.CFrame
	local Size = Part.Size
	local Right, Up, Look = CFrameValue.RightVector, CFrameValue.UpVector, CFrameValue.LookVector

	local IsWedge = Part:IsA("WedgePart")
	local PartShape: Enum.PartType? = nil
	if Part:IsA("Part") then
		PartShape = Part.Shape
		IsWedge = PartShape == Enum.PartType.Wedge
	end

	if IsWedge then
		return SHAPE_WEDGE, Size, -Right, Up, -Look
	elseif PartShape == Enum.PartType.Ball then
		return SHAPE_SPHERE, Size, Right, Up, Look
	elseif PartShape == Enum.PartType.Cylinder then
		return SHAPE_CYLINDER, Vector3.new(Size.Y, Size.X, Size.Z), Up, Right, -Look
	end

	return SHAPE_CUBE, Size, Right, Up, Look
end

-- gives the id back, calling it twice for the same part does nothing
local function FreeEntity(Part: BasePart)
	local Id = PartToId[Part]
	if not Id then
		return
	end

	-- tell listeners first, the entity is still intact here
	EcsModule.EntityFreed:Fire(Id, Generations[Id])

	local Connection = PartConnections[Part]
	if Connection then
		Connection:Disconnect()
		PartConnections[Part] = nil
	end

	PartToId[Part] = nil
	IdToPart[Id] = nil

	-- wipe the settings (alive bit goes to 0 so everything skips it) and zero the size so it can't cast shadows
	ComponentLibrary.ClearSettings(Id, EcsStorageTable)
	ComponentLibrary.AddSizeComponent(Vector3.zero, Id, EcsStorageTable)

	-- old handles are dead from here
	Generations[Id] += 1
	table.insert(FreeIds, Id)
end

local function RegisterPart(descendant: Instance): boolean
	if descendant:IsA("Terrain") then
		return false
	end

	if not descendant:IsA("BasePart") then
		return false
	end

	-- DescendantAdded also fires when a part just moves around in workspace
	if PartToId[descendant] then
		return false
	end

	if descendant.Transparency >= 1 then
		return false
	end

	-- reuse a freed id first
	local Id: number
	if #FreeIds > 0 then
		Id = table.remove(FreeIds) :: number
	else
		if CurrentEntityCount >= MaxEntities then
			-- this part never gets collision or rendering, so say so once instead of failing silently
			if not HasWarnedFull then
				HasWarnedFull = true
				warn(
					string.format(
						"[EcsStorage] ECS is full (%d parts). %s and every part after it has no collision and no rendering. "
							.. "Raise EcsConfigs.MaxEntities (hard ceiling is 65535, the hash grid stores ids in 16 bits).",
						MaxEntities,
						descendant:GetFullName()
					)
				)
			end
			return false
		end

		CurrentEntityCount += 1
		Id = CurrentEntityCount
	end

	PartToId[descendant] = Id
	IdToPart[Id] = descendant

	local Color = descendant.Color
	local R = math.round(Color.R * 255)
	local G = math.round(Color.G * 255)
	local B = math.round(Color.B * 255)
	local ShapeId, ShapeSize, ShapeRight, ShapeUp, ShapeLook = GetShapeLayout(descendant)

	-- default settings = alive + should render, no oop object. the shape id goes in right after
	ComponentLibrary.AddSettingsComponent(Id, EcsStorageTable)
	ComponentLibrary.SetShapeId(ShapeId, Id, EcsStorageTable)
	ComponentLibrary.AddPositionComponent(descendant.Position, Id, EcsStorageTable)
	ComponentLibrary.AddOrientationComponent(descendant.Orientation, Id, EcsStorageTable)
	ComponentLibrary.AddDirectionComponent(ShapeRight, ShapeUp, ShapeLook, Id, EcsStorageTable)
	ComponentLibrary.AddSizeComponent(ShapeSize, Id, EcsStorageTable)
	ComponentLibrary.AddVisualComponent(R, G, B, Id, EcsStorageTable)

	if not descendant.Anchored then
		table.insert(MovingParts, { Part = descendant, Id = Id })
	end

	return true
end

function EcsModule.PopulateStorageFromWorkspace(): number
	-- everything alive gets thrown away, tell listeners so oop slots are given back
	for Id in IdToPart do
		EcsModule.EntityFreed:Fire(Id, Generations[Id])
	end

	for _, Connection in PartConnections do
		Connection:Disconnect()
	end
	table.clear(PartConnections)
	table.clear(PartToId)
	table.clear(IdToPart)
	table.clear(FreeIds)
	table.clear(MovingParts)
	CurrentEntityCount = 0

	-- kill every old handle, even if its id lands on the same part again
	for Id = 1, MaxEntities do
		Generations[Id] += 1
	end

	-- all slots to 0 = nothing alive
	buffer.fill(SettingsBuffer, 0, 0)

	for _, descendant in workspace:GetDescendants() do
		RegisterPart(descendant)
	end

	return CurrentEntityCount
end

function EcsModule.UpdateMovingParts()
	for index = #MovingParts, 1, -1 do
		local entry = MovingParts[index]
		local part = entry.Part

		if PartToId[part] ~= entry.Id then
			-- already freed, the id might belong to another part now so stop tracking
			table.remove(MovingParts, index)
		elseif part.Parent == nil then
			-- part got removed (old character etc), free it and stop tracking
			FreeEntity(part)
			table.remove(MovingParts, index)
		else
			-- same axis arrangement as when it was registered, or cylinders and wedges would flip
			local _, _, ShapeRight, ShapeUp, ShapeLook = GetShapeLayout(part)
			ComponentLibrary.AddPositionComponent(part.Position, entry.Id, EcsStorageTable)
			ComponentLibrary.AddOrientationComponent(part.Orientation, entry.Id, EcsStorageTable)
			ComponentLibrary.AddDirectionComponent(ShapeRight, ShapeUp, ShapeLook, entry.Id, EcsStorageTable)
		end
	end
end

function EcsModule.AddPart(descendant: Instance): boolean
	return RegisterPart(descendant)
end

-- handle for an id that's alive right now, nil if nobody owns it
function EcsModule.GetHandle(Id: number): EntityHandle?
	if not IdToPart[Id] then
		return nil
	end

	return { Id = Id, Generation = Generations[Id] }
end

function EcsModule.GetHandleFromPart(Part: BasePart): EntityHandle?
	local Id = PartToId[Part]
	if not Id then
		return nil
	end

	return EcsModule.GetHandle(Id)
end

-- check this before trusting a stored handle
function EcsModule.IsAlive(Handle: EntityHandle): boolean
	return IdToPart[Handle.Id] ~= nil and Generations[Handle.Id] == Handle.Generation
end

function EcsModule.GetStorage(): EcsTypes.EcsStorageTable
	return EcsStorageTable
end

function EcsModule.GetEntityCount(): number
	return CurrentEntityCount
end

return EcsModule