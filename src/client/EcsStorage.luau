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

	return true
end

function EcsModule.PopulateStorageFromWorkspace(): number
	CurrentEntityCount = 0
	buffer.fill(SettingsBuffer, 0, 0)

	for _, descendant in workspace:GetDescendants() do
		RegisterPart(descendant)
	end

	return CurrentEntityCount
end

function EcsModule.AddPart(descendant: Instance): boolean
	return RegisterPart(descendant)
end

function EcsModule.GetStorage(): EcsTypes.EcsStorageTable
	return EcsStorageTable
end

return EcsModule
