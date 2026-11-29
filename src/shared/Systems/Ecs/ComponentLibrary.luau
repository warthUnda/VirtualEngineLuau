--!strict
--!native
--!optimize 2

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Libraries --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const EcsConfigs = require(SharedFolder:WaitForChild("Configs"):WaitForChild("EcsConfigs"))
const SettingsComponent = require(script.Parent)
const EcsBitfieldHelper = require(script.Parent:WaitForChild("EcsBitfieldHelper"))

-- Configs --
const VISUAL_STRIDE = EcsConfigs.VisualStride :: number
const POSITION_STRIDE = EcsConfigs.PositionStride :: number
const ORIENTATION_STRIDE = EcsConfigs.OrientationStride :: number
const DIRECTION_STRIDE = EcsConfigs.DirectionStride :: number
const SIZE_STRIDE = EcsConfigs.SizeStride :: number

-- Tables --
local ComponentLibrary = {}

-- Functions --

-- ============================================================================
-- 1. SETTINGS & IDENTIFIER COMPONENTS
-- ============================================================================

--[=[
	Initializes or writes the `Settings` component word for `Id`.

	@param Id number -- 1-based entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable -- Target ECS storage.
	@param Bitfield number? -- Optional explicit bitfield flags.
]=]
function ComponentLibrary.AddSettingsComponent(Id: number, EcsStorage: EcsTypes.EcsStorageTable, Bitfield: number?)
	SettingsComponent.WriteSettings(Id, EcsStorage.Settings, Bitfield)
end

--[=[
	Reads the raw 32-bit `Settings` component word for `Id`.

	@param Id number -- 1-based entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable -- Target ECS storage.
	@return number -- Raw unsigned 32-bit settings word.
]=]
function ComponentLibrary.ReadSettingsComponent(Id: number, EcsStorage: EcsTypes.EcsStorageTable): number
	return SettingsComponent.ReadSettings(Id, EcsStorage.Settings)
end

--[=[
	Clears all `Settings` bits for `Id`.

	@param Id number -- 1-based entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable -- Target ECS storage.
]=]
function ComponentLibrary.ClearSettings(Id: number, EcsStorage: EcsTypes.EcsStorageTable)
	SettingsComponent.ClearSettings(Id, EcsStorage.Settings)
end

--[=[
	Checks whether `Id` is marked alive.

	@param Id number -- 1-based entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable -- Target ECS storage.
	@return boolean -- True when alive.
]=]
function ComponentLibrary.IsAlive(Id: number, EcsStorage: EcsTypes.EcsStorageTable): boolean
	return SettingsComponent.IsAlive(Id, EcsStorage.Settings)
end

--[=[
	Checks whether `Id` is both alive and renderable.

	@param Id number -- 1-based entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable -- Target ECS storage.
	@return boolean -- True when renderable.
]=]
function ComponentLibrary.ShouldRender(Id: number, EcsStorage: EcsTypes.EcsStorageTable): boolean
	return SettingsComponent.ShouldRender(Id, EcsStorage.Settings)
end

--[=[
	Updates the render visibility flag on `Id`.

	@param Value boolean -- Desired visibility state.
	@param Id number -- 1-based entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable -- Target ECS storage.
]=]
function ComponentLibrary.SetShouldRender(Value: boolean, Id: number, EcsStorage: EcsTypes.EcsStorageTable)
	SettingsComponent.SetShouldRender(Id, EcsStorage.Settings, Value)
end

--[=[
	Checks whether `Id` has an attached OOP object ID.

	@param Id number -- 1-based entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable -- Target ECS storage.
	@return boolean -- True when linked to OOP.
]=]
function ComponentLibrary.HasOopObject(Id: number, EcsStorage: EcsTypes.EcsStorageTable): boolean
	return SettingsComponent.HasOopObject(Id, EcsStorage.Settings)
end

--[=[
	Writes `OopId` (`0..1023`) into `Id`'s `Settings` word.

	@param OopId number -- OOP slot ID (`0` unlinks).
	@param Id number -- 1-based entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable -- Target ECS storage.
]=]
function ComponentLibrary.SetOopId(OopId: number, Id: number, EcsStorage: EcsTypes.EcsStorageTable)
	SettingsComponent.WriteOopId(Id, EcsStorage.Settings, OopId)
end

--[=[
	Reads `OopId` (`0..1023`) from `Id`'s `Settings` word.

	@param Id number -- 1-based entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable -- Target ECS storage.
	@return number -- Linked OOP slot ID (`0` when unlinked).
]=]
function ComponentLibrary.GetOopId(Id: number, EcsStorage: EcsTypes.EcsStorageTable): number
	return SettingsComponent.ReadOopId(Id, EcsStorage.Settings)
end

--[=[
	Writes `ShapeId` (`0..15`) into `Id`'s `Settings` word.

	@param ShapeId number -- Mesh shape ID.
	@param Id number -- 1-based entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable -- Target ECS storage.
]=]
function ComponentLibrary.SetShapeId(ShapeId: number, Id: number, EcsStorage: EcsTypes.EcsStorageTable)
	SettingsComponent.WriteShapeId(Id, EcsStorage.Settings, ShapeId)
end

--[=[
	Reads `ShapeId` (`0..15`) from `Id`'s `Settings` word.

	@param Id number -- 1-based entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable -- Target ECS storage.
	@return number -- Mesh shape ID.
]=]
function ComponentLibrary.GetShapeId(Id: number, EcsStorage: EcsTypes.EcsStorageTable): number
	return SettingsComponent.ReadShapeId(Id, EcsStorage.Settings)
end

--[=[
	Writes `TextureId` (`0..255`) into `Id`'s `Settings` word.

	@param TextureId number -- Texture registry ID (`0` = untextured).
	@param Id number -- 1-based entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable -- Target ECS storage.
]=]
function ComponentLibrary.SetTextureId(TextureId: number, Id: number, EcsStorage: EcsTypes.EcsStorageTable)
	SettingsComponent.WriteTextureId(Id, EcsStorage.Settings, TextureId)
end

--[=[
	Reads `TextureId` (`0..255`) from `Id`'s `Settings` word.

	@param Id number -- 1-based entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable -- Target ECS storage.
	@return number -- Texture registry ID (`0` = untextured).
]=]
function ComponentLibrary.GetTextureId(Id: number, EcsStorage: EcsTypes.EcsStorageTable): number
	return SettingsComponent.ReadTextureId(Id, EcsStorage.Settings)
end

-- ============================================================================
-- 2. TRANSFORM, SIZE & 4-BYTE RGBA VISUAL COMPONENTS
-- ============================================================================

--[=[
	Writes world-space center `Position` (`12B`) for `Id`.

	@param PositionVector Vector3 -- World position.
	@param Id number -- 1-based entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable -- Target ECS storage.
]=]
function ComponentLibrary.AddPositionComponent(
	PositionVector: Vector3,
	Id: number,
	EcsStorage: EcsTypes.EcsStorageTable
)
	const PositionBuffer = EcsStorage.Position
	const Offset = (Id - 1) * POSITION_STRIDE
	buffer.writef32(PositionBuffer, Offset, PositionVector.X)
	buffer.writef32(PositionBuffer, Offset + 4, PositionVector.Y)
	buffer.writef32(PositionBuffer, Offset + 8, PositionVector.Z)
end

--[=[
	Reads world-space center `Position` (`12B`) for `Id`.

	@param Id number -- 1-based entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable -- Target ECS storage.
	@return Vector3 -- World position.
]=]
function ComponentLibrary.ReadPositionComponent(Id: number, EcsStorage: EcsTypes.EcsStorageTable): Vector3
	return EcsBitfieldHelper.ReadVector3(EcsStorage.Position, (Id - 1) * POSITION_STRIDE)
end

--[=[
	Writes Euler `Orientation` (`12B`) for `Id`.

	@param OrientationVector Vector3 -- Euler orientation in degrees.
	@param Id number -- 1-based entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable -- Target ECS storage.
]=]
function ComponentLibrary.AddOrientationComponent(
	OrientationVector: Vector3,
	Id: number,
	EcsStorage: EcsTypes.EcsStorageTable
)
	const OrientationBuffer = EcsStorage.Orientation
	const Offset = (Id - 1) * ORIENTATION_STRIDE
	buffer.writef32(OrientationBuffer, Offset, OrientationVector.X)
	buffer.writef32(OrientationBuffer, Offset + 4, OrientationVector.Y)
	buffer.writef32(OrientationBuffer, Offset + 8, OrientationVector.Z)
end

--[=[
	Reads Euler `Orientation` (`12B`) for `Id`.

	@param Id number -- 1-based entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable -- Target ECS storage.
	@return Vector3 -- Euler orientation in degrees.
]=]
function ComponentLibrary.ReadOrientationComponent(Id: number, EcsStorage: EcsTypes.EcsStorageTable): Vector3
	return EcsBitfieldHelper.ReadVector3(EcsStorage.Orientation, (Id - 1) * ORIENTATION_STRIDE)
end

--[=[
	Writes orthonormal `[RightVector, UpVector, LookVector]` (`36B`) for `Id`.

	@param RightVector Vector3 -- Local +X basis axis.
	@param UpVector Vector3 -- Local +Y basis axis.
	@param LookVector Vector3 -- Local -Z/forward basis axis.
	@param Id number -- 1-based entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable -- Target ECS storage.
]=]
function ComponentLibrary.AddDirectionComponent(
	RightVector: Vector3,
	UpVector: Vector3,
	LookVector: Vector3,
	Id: number,
	EcsStorage: EcsTypes.EcsStorageTable
)
	const DirectionBuffer = EcsStorage.Direction
	const Offset = (Id - 1) * DIRECTION_STRIDE
	buffer.writef32(DirectionBuffer, Offset, RightVector.X)
	buffer.writef32(DirectionBuffer, Offset + 4, RightVector.Y)
	buffer.writef32(DirectionBuffer, Offset + 8, RightVector.Z)
	buffer.writef32(DirectionBuffer, Offset + 12, UpVector.X)
	buffer.writef32(DirectionBuffer, Offset + 16, UpVector.Y)
	buffer.writef32(DirectionBuffer, Offset + 20, UpVector.Z)
	buffer.writef32(DirectionBuffer, Offset + 24, LookVector.X)
	buffer.writef32(DirectionBuffer, Offset + 28, LookVector.Y)
	buffer.writef32(DirectionBuffer, Offset + 32, LookVector.Z)
end

--[=[
	Reads orthonormal `(RightVector, UpVector, LookVector)` (`36B`) for `Id`.

	@param Id number -- 1-based entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable -- Target ECS storage.
	@return (Vector3, Vector3, Vector3) -- `(RightVector, UpVector, LookVector)`.
]=]
function ComponentLibrary.ReadDirectionComponent(
	Id: number,
	EcsStorage: EcsTypes.EcsStorageTable
): (Vector3, Vector3, Vector3)
	const DirectionBuffer = EcsStorage.Direction
	const Offset = (Id - 1) * DIRECTION_STRIDE
	return EcsBitfieldHelper.ReadVector3(DirectionBuffer, Offset),
		EcsBitfieldHelper.ReadVector3(DirectionBuffer, Offset + 12),
		EcsBitfieldHelper.ReadVector3(DirectionBuffer, Offset + 24)
end

--[=[
	Writes full box `Size` (`12B`) for `Id`.

	@param SizeVector Vector3 -- Full extents `(X, Y, Z)`.
	@param Id number -- 1-based entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable -- Target ECS storage.
]=]
function ComponentLibrary.AddSizeComponent(SizeVector: Vector3, Id: number, EcsStorage: EcsTypes.EcsStorageTable)
	const SizeBuffer = EcsStorage.Size
	const Offset = (Id - 1) * SIZE_STRIDE
	buffer.writef32(SizeBuffer, Offset, SizeVector.X)
	buffer.writef32(SizeBuffer, Offset + 4, SizeVector.Y)
	buffer.writef32(SizeBuffer, Offset + 8, SizeVector.Z)
end

--[=[
	Reads full box `Size` (`12B`) for `Id`.

	@param Id number -- 1-based entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable -- Target ECS storage.
	@return Vector3 -- Full extents `(X, Y, Z)`.
]=]
function ComponentLibrary.ReadSizeComponent(Id: number, EcsStorage: EcsTypes.EcsStorageTable): Vector3
	return EcsBitfieldHelper.ReadVector3(EcsStorage.Size, (Id - 1) * SIZE_STRIDE)
end

--[=[
	Writes a 4-byte aligned `u32` RGBA `Visual` color for `Id` with `NaN` clamping.

	@param R number -- Red channel `[0, 255]`.
	@param G number -- Green channel `[0, 255]`.
	@param B number -- Blue channel `[0, 255]`.
	@param Id number -- 1-based entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable -- Target ECS storage.
	@param A number? -- Optional alpha channel `[0, 255]` (defaults to `255`).
]=]
function ComponentLibrary.AddVisualComponent(
	R: number,
	G: number,
	B: number,
	Id: number,
	EcsStorage: EcsTypes.EcsStorageTable,
	A: number?
)
	const CleanR = EcsBitfieldHelper.SanitizeByte(R, 0)
	const CleanG = EcsBitfieldHelper.SanitizeByte(G, 0)
	const CleanB = EcsBitfieldHelper.SanitizeByte(B, 0)
	const CleanA = EcsBitfieldHelper.SanitizeByte(if A ~= nil then A else 255, 255)
	const PackedRGBA = bit32.bor(
		CleanR,
		bit32.lshift(CleanG, 8),
		bit32.lshift(CleanB, 16),
		bit32.lshift(CleanA, 24)
	)
	buffer.writeu32(EcsStorage.Visual, (Id - 1) * VISUAL_STRIDE, PackedRGBA)
end

--[=[
	Reads the 4-byte aligned `Visual` RGBA channels `(R, G, B, A)` for `Id`.

	@param Id number -- 1-based entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable -- Target ECS storage.
	@return (number, number, number, number) -- `(R, G, B, A)` in `[0, 255]`.
]=]
function ComponentLibrary.ReadVisualComponent(
	Id: number,
	EcsStorage: EcsTypes.EcsStorageTable
): (number, number, number, number)
	const Packed = buffer.readu32(EcsStorage.Visual, (Id - 1) * VISUAL_STRIDE)
	return bit32.band(Packed, 0xFF),
		bit32.band(bit32.rshift(Packed, 8), 0xFF),
		bit32.band(bit32.rshift(Packed, 16), 0xFF),
		bit32.rshift(Packed, 24)
end

return ComponentLibrary
