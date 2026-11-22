local EcsTypes = require(game.ReplicatedStorage.Shared.Types.EcsTypes)
local EcsConfigs = require(game.ReplicatedStorage.Shared.Configs.EcsConfigs)
local SettingsComponent = require(script.Parent.SettingsComponent)

local VisualStride = EcsConfigs.VisualStride
local PositionStride = EcsConfigs.PositionStride
local OrientationStride = EcsConfigs.OrientationStride
local DirectionStride = EcsConfigs.DirectionStride
local SizeStride = EcsConfigs.SizeStride

local ComponentLibrary = {}

local function ReadVector3(TargetBuffer: buffer, Offset: number): Vector3
	return Vector3.new(
		buffer.readf32(TargetBuffer, Offset),
		buffer.readf32(TargetBuffer, Offset + 4),
		buffer.readf32(TargetBuffer, Offset + 8)
	)
end

-- default bitfield has alive + should render on
function ComponentLibrary.AddSettingsComponent(Id: number, EcsStorage: EcsTypes.EcsStorageTable, Bitfield: number?)
	SettingsComponent.WriteSettings(Id, EcsStorage.Settings :: buffer, Bitfield)
end

function ComponentLibrary.ReadSettingsComponent(Id: number, EcsStorage: EcsTypes.EcsStorageTable): number
	return SettingsComponent.ReadSettings(Id, EcsStorage.Settings :: buffer)
end

-- frees the slot (alive, flags, shape id and oop id all go to 0)
function ComponentLibrary.ClearSettings(Id: number, EcsStorage: EcsTypes.EcsStorageTable)
	SettingsComponent.ClearSettings(Id, EcsStorage.Settings :: buffer)
end

function ComponentLibrary.IsAlive(Id: number, EcsStorage: EcsTypes.EcsStorageTable): boolean
	return SettingsComponent.IsAlive(Id, EcsStorage.Settings :: buffer)
end

function ComponentLibrary.ShouldRender(Id: number, EcsStorage: EcsTypes.EcsStorageTable): boolean
	return SettingsComponent.ShouldRender(Id, EcsStorage.Settings :: buffer)
end

function ComponentLibrary.SetShouldRender(Value: boolean, Id: number, EcsStorage: EcsTypes.EcsStorageTable)
	SettingsComponent.SetShouldRender(Id, EcsStorage.Settings :: buffer, Value)
end

function ComponentLibrary.HasOopObject(Id: number, EcsStorage: EcsTypes.EcsStorageTable): boolean
	return SettingsComponent.HasOopObject(Id, EcsStorage.Settings :: buffer)
end

function ComponentLibrary.SetOopId(OopId: number, Id: number, EcsStorage: EcsTypes.EcsStorageTable)
	SettingsComponent.WriteOopId(Id, EcsStorage.Settings :: buffer, OopId)
end

function ComponentLibrary.GetOopId(Id: number, EcsStorage: EcsTypes.EcsStorageTable): number
	return SettingsComponent.ReadOopId(Id, EcsStorage.Settings :: buffer)
end

-- shape id is 0 to 15, the renderer reads it
function ComponentLibrary.SetShapeId(ShapeId: number, Id: number, EcsStorage: EcsTypes.EcsStorageTable)
	SettingsComponent.WriteShapeId(Id, EcsStorage.Settings :: buffer, ShapeId)
end

function ComponentLibrary.GetShapeId(Id: number, EcsStorage: EcsTypes.EcsStorageTable): number
	return SettingsComponent.ReadShapeId(Id, EcsStorage.Settings :: buffer)
end

function ComponentLibrary.AddPositionComponent(
	PositionVector: Vector3,
	Id: number,
	EcsStorage: EcsTypes.EcsStorageTable
)
	local PositionBuffer = EcsStorage.Position :: buffer

	local IdToBuffer = (Id - 1) * PositionStride
	buffer.writef32(PositionBuffer, IdToBuffer, PositionVector.X)
	buffer.writef32(PositionBuffer, IdToBuffer + 4, PositionVector.Y)
	buffer.writef32(PositionBuffer, IdToBuffer + 8, PositionVector.Z)
end

function ComponentLibrary.ReadPositionComponent(Id: number, EcsStorage: EcsTypes.EcsStorageTable): Vector3
	local PositionBuffer = EcsStorage.Position :: buffer
	local IdToBuffer = (Id - 1) * PositionStride
	return ReadVector3(PositionBuffer, IdToBuffer)
end

function ComponentLibrary.AddOrientationComponent(
	OrientationVector: Vector3,
	Id: number,
	EcsStorage: EcsTypes.EcsStorageTable
)
	local OrientationBuffer = EcsStorage.Orientation :: buffer

	local IdToBuffer = (Id - 1) * OrientationStride
	buffer.writef32(OrientationBuffer, IdToBuffer, OrientationVector.X)
	buffer.writef32(OrientationBuffer, IdToBuffer + 4, OrientationVector.Y)
	buffer.writef32(OrientationBuffer, IdToBuffer + 8, OrientationVector.Z)
end

function ComponentLibrary.ReadOrientationComponent(Id: number, EcsStorage: EcsTypes.EcsStorageTable): Vector3
	local OrientationBuffer = EcsStorage.Orientation :: buffer
	local IdToBuffer = (Id - 1) * OrientationStride
	return ReadVector3(OrientationBuffer, IdToBuffer)
end

function ComponentLibrary.AddDirectionComponent(
	RightVector: Vector3,
	UpVector: Vector3,
	LookVector: Vector3,
	Id: number,
	EcsStorage: EcsTypes.EcsStorageTable
)
	local DirectionBuffer = EcsStorage.Direction :: buffer

	local IdToBuffer = (Id - 1) * DirectionStride
	buffer.writef32(DirectionBuffer, IdToBuffer, RightVector.X)
	buffer.writef32(DirectionBuffer, IdToBuffer + 4, RightVector.Y)
	buffer.writef32(DirectionBuffer, IdToBuffer + 8, RightVector.Z)
	buffer.writef32(DirectionBuffer, IdToBuffer + 12, UpVector.X)
	buffer.writef32(DirectionBuffer, IdToBuffer + 16, UpVector.Y)
	buffer.writef32(DirectionBuffer, IdToBuffer + 20, UpVector.Z)
	buffer.writef32(DirectionBuffer, IdToBuffer + 24, LookVector.X)
	buffer.writef32(DirectionBuffer, IdToBuffer + 28, LookVector.Y)
	buffer.writef32(DirectionBuffer, IdToBuffer + 32, LookVector.Z)
end

function ComponentLibrary.ReadDirectionComponent(
	Id: number,
	EcsStorage: EcsTypes.EcsStorageTable
): (Vector3, Vector3, Vector3)
	local DirectionBuffer = EcsStorage.Direction :: buffer
	local IdToBuffer = (Id - 1) * DirectionStride
	local RightVector = ReadVector3(DirectionBuffer, IdToBuffer)
	local UpVector = ReadVector3(DirectionBuffer, IdToBuffer + 12)
	local LookVector = ReadVector3(DirectionBuffer, IdToBuffer + 24)
	return RightVector, UpVector, LookVector
end

function ComponentLibrary.AddSizeComponent(SizeVector: Vector3, Id: number, EcsStorage: EcsTypes.EcsStorageTable)
	local SizeBuffer = EcsStorage.Size :: buffer

	local IdToBuffer = (Id - 1) * SizeStride
	buffer.writef32(SizeBuffer, IdToBuffer, SizeVector.X)
	buffer.writef32(SizeBuffer, IdToBuffer + 4, SizeVector.Y)
	buffer.writef32(SizeBuffer, IdToBuffer + 8, SizeVector.Z)
end

function ComponentLibrary.ReadSizeComponent(Id: number, EcsStorage: EcsTypes.EcsStorageTable): Vector3
	local SizeBuffer = EcsStorage.Size :: buffer
	local IdToBuffer = (Id - 1) * SizeStride
	return ReadVector3(SizeBuffer, IdToBuffer)
end

function ComponentLibrary.AddVisualComponent(
	R: number,
	G: number,
	B: number,
	Id: number,
	EcsStorage: EcsTypes.EcsStorageTable
)
	local VisualBuffer = EcsStorage.Visual :: buffer

	local IdToBuffer = (Id - 1) * VisualStride
	buffer.writeu8(VisualBuffer, IdToBuffer, R)
	buffer.writeu8(VisualBuffer, IdToBuffer + 1, G)
	buffer.writeu8(VisualBuffer, IdToBuffer + 2, B)
end

function ComponentLibrary.ReadVisualComponent(Id: number, EcsStorage: EcsTypes.EcsStorageTable): (number, number, number)
	local VisualBuffer = EcsStorage.Visual :: buffer
	local IdToBuffer = (Id - 1) * VisualStride
	local R = buffer.readu8(VisualBuffer, IdToBuffer)
	local G = buffer.readu8(VisualBuffer, IdToBuffer + 1)
	local B = buffer.readu8(VisualBuffer, IdToBuffer + 2)
	return R, G, B
end

return ComponentLibrary