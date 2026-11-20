-- runs once
local EcsConfigs = require(game.ReplicatedStorage.Shared.Configs.EcsConfigs)
local EcsTypes = require(game.ReplicatedStorage.Shared.Types.EcsTypes)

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

local ComponentLibrary = require(game.ReplicatedStorage.Shared.Systems.Ecs.ComponentLibrary)

local CurrentEntityCount = 0

-- parts that can move, so we can refresh their position every frame
local MovingParts: { { Part: BasePart, Id: number } } = {}

local function RegisterPart(descendant: Instance): boolean
	if descendant:IsA("Terrain") then
		return false
	end

	if not descendant:IsA("BasePart") then
		return false
	end

	if descendant.Transparency >= 1 then
		return false
	end

	if CurrentEntityCount >= MaxEntities then
		return false
	end

	CurrentEntityCount += 1
	local Id = CurrentEntityCount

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
	CurrentEntityCount = 0
		table.clear(MovingParts)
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

		if part.Parent == nil then
			-- part was removed (like an old character), shrink it to nothing and stop tracking it
			ComponentLibrary.AddSizeComponent(Vector3.zero, entry.Id, EcsStorageTable)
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

function EcsModule.GetStorage(): EcsTypes.EcsStorageTable
	return EcsStorageTable
end

return EcsModule
