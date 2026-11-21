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

-- fires (Id, Generation) right BEFORE an entity gets wiped, so listeners can still read its data
-- the oop linker uses this to give its oop slot back
EcsModule.EntityFreed = GoodSignal.new()

local ComponentLibrary = require(game.ReplicatedStorage.Shared.Systems.Ecs.ComponentLibrary)

-- a handle is an id + the generation it had when we handed it out
-- if the generation doesn't match anymore, the id got reused and the handle is stale
export type EntityHandle = {
	Id: number,
	Generation: number,
}

local CurrentEntityCount = 0 -- highest id we ever handed out

-- ids that were freed and can be given out again, we just pop the last one
local FreeIds: { number } = {}

-- goes up by 1 every time an id gets freed (and on every repopulate)
-- starts at 1 so a handle never has generation 0
local Generations: { number } = table.create(MaxEntities, 1)

-- who owns what right now, only alive ids are in here
local IdToPart: { [number]: BasePart } = {}
local PartToId: { [BasePart]: number } = {}
local PartConnections: { [BasePart]: RBXScriptConnection } = {}

-- parts that can move, so we can refresh their position every frame
local MovingParts: { { Part: BasePart, Id: number } } = {}

-- gives the id back. safe to call twice for the same part, the second time does nothing
local function FreeEntity(Part: BasePart)
	local Id = PartToId[Part]
	if not Id then
		return
	end

	-- tell everyone first, the entity is still fully alive at this point
	EcsModule.EntityFreed:Fire(Id, Generations[Id])

	local Connection = PartConnections[Part]
	if Connection then
		Connection:Disconnect()
		PartConnections[Part] = nil
	end

	PartToId[Part] = nil
	IdToPart[Id] = nil

	-- wipe the slot so the renderer skips it (it ignores settings == 0 and zero sized stuff)
	ComponentLibrary.AddSettingsComponent(Id, EcsStorageTable, 0)
	ComponentLibrary.AddSizeComponent(Vector3.zero, Id, EcsStorageTable)

	-- this is the important bit, anything still holding the old generation is dead now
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

	-- already has an id (DescendantAdded also fires when a part just gets moved around in workspace)
	if PartToId[descendant] then
		return false
	end

	if descendant.Transparency >= 1 then
		return false
	end

	-- reuse a freed id first, only make a new one if there's nothing to reuse
	local Id: number
	if #FreeIds > 0 then
		Id = table.remove(FreeIds) :: number
	else
		if CurrentEntityCount >= MaxEntities then
			return false
		end

		CurrentEntityCount += 1
		Id = CurrentEntityCount
	end

	PartToId[descendant] = Id
	IdToPart[Id] = descendant

	-- when the part leaves workspace (destroyed, reparented, whatever) we free its id
	-- this also covers anchored parts, they're not in MovingParts so nothing else would notice
	PartConnections[descendant] = descendant.AncestryChanged:Connect(function()
		if not descendant:IsDescendantOf(workspace) then
			FreeEntity(descendant)
		end
	end)

	local CFrameValue = descendant.CFrame
	local Color = descendant.Color
	local R = math.round(Color.R * 255)
	local G = math.round(Color.G * 255)
	local B = math.round(Color.B * 255)

	ComponentLibrary.AddSettingsComponent(Id, EcsStorageTable)
	ComponentLibrary.AddPositionComponent(descendant.Position, Id, EcsStorageTable)
	ComponentLibrary.AddOrientationComponent(descendant.Orientation, Id, EcsStorageTable)
	ComponentLibrary.AddDirectionComponent(
		CFrameValue.RightVector,
		CFrameValue.UpVector,
		CFrameValue.LookVector,
		Id,
		EcsStorageTable
	)
	ComponentLibrary.AddSizeComponent(descendant.Size, Id, EcsStorageTable)
	ComponentLibrary.AddVisualComponent(R, G, B, Id, EcsStorageTable)

	if not descendant.Anchored then
		table.insert(MovingParts, { Part = descendant, Id = Id })
	end

	return true
end

function EcsModule.PopulateStorageFromWorkspace(): number
	-- everything alive is about to be thrown away, so tell listeners (oop slots need to be given back)
	for Id in IdToPart do
		EcsModule.EntityFreed:Fire(Id, Generations[Id])
	end

	-- throw away everything from the last time
	for _, Connection in PartConnections do
		Connection:Disconnect()
	end
	table.clear(PartConnections)
	table.clear(PartToId)
	table.clear(IdToPart)
	table.clear(FreeIds)
	table.clear(MovingParts)
	CurrentEntityCount = 0

	-- every old handle should die here, even if its id ends up on the same part again
	for Id = 1, MaxEntities do
		Generations[Id] += 1
	end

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
			-- already freed, and the id might even belong to some other part by now, so stop tracking it
			table.remove(MovingParts, index)
		elseif part.Parent == nil then
			-- part was removed (like an old character), free its id and stop tracking it
			FreeEntity(part)
			table.remove(MovingParts, index)
		else
			local cf = part.CFrame
			ComponentLibrary.AddPositionComponent(part.Position, entry.Id, EcsStorageTable)
			ComponentLibrary.AddOrientationComponent(part.Orientation, entry.Id, EcsStorageTable)
			ComponentLibrary.AddDirectionComponent(cf.RightVector, cf.UpVector, cf.LookVector, entry.Id, EcsStorageTable)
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

-- check this before you trust a stored handle
function EcsModule.IsAlive(Handle: EntityHandle): boolean
	return IdToPart[Handle.Id] ~= nil and Generations[Handle.Id] == Handle.Generation
end

function EcsModule.GetStorage(): EcsTypes.EcsStorageTable
	return EcsStorageTable
end

return EcsModule