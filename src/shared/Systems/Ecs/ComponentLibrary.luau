--!strict
--!native
--!optimize 2

--[=[
	@class ComponentLibrary
	High-level ECS component read/write wrappers that synchronize component buffers
	and bump per-entity dirty/version metadata via `SettingsComponent`.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")

-- Libraries --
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
-- 1. SETTINGS & BITFIELD COMPONENT ACCESSORS
-- ============================================================================

--[=[
	Writes settings flags for `Id` and marks the entity dirty.
	@param Id number -- 1-based entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable -- Target ECS storage.
	@param Bitfield number? -- Optional raw settings bitfield.
]=]
function ComponentLibrary.AddSettingsComponent(Id: number, EcsStorage: EcsTypes.EcsStorageTable, Bitfield: number?)
	SettingsComponent.WriteSettings(Id, EcsStorage.Settings, Bitfield)
	SettingsComponent.MarkDirty(Id, EcsStorage)
end

--[=[
	Reads raw settings `u32` for `Id`.
	@param Id number -- 1-based entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable -- Source ECS storage.
	@return number
]=]
function ComponentLibrary.ReadSettingsComponent(Id: number, EcsStorage: EcsTypes.EcsStorageTable): number
	return SettingsComponent.ReadSettings(Id, EcsStorage.Settings)
end

--[=[
	Zeroes settings for `Id` and marks the entity dirty.
	@param Id number -- 1-based entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable -- Target ECS storage.
]=]
function ComponentLibrary.ClearSettings(Id: number, EcsStorage: EcsTypes.EcsStorageTable)
	SettingsComponent.ClearSettings(Id, EcsStorage.Settings)
	SettingsComponent.MarkDirty(Id, EcsStorage)
end

--[=[
	Returns whether `Id` has the alive bit set.
	@param Id number -- 1-based entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable -- Source ECS storage.
	@return boolean
]=]
function ComponentLibrary.IsAlive(Id: number, EcsStorage: EcsTypes.EcsStorageTable): boolean
	return SettingsComponent.IsAlive(Id, EcsStorage.Settings)
end

--[=[
	Returns whether `Id` is alive and visible for rendering.
	@param Id number -- 1-based entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable -- Source ECS storage.
	@return boolean
]=]
function ComponentLibrary.ShouldRender(Id: number, EcsStorage: EcsTypes.EcsStorageTable): boolean
	return SettingsComponent.ShouldRender(Id, EcsStorage.Settings)
end

--[=[
	Sets or clears the render visibility bit for `Id` and marks the entity dirty.
	@param Value boolean -- Target visibility state.
	@param Id number -- 1-based entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable -- Target ECS storage.
]=]
function ComponentLibrary.SetShouldRender(Value: boolean, Id: number, EcsStorage: EcsTypes.EcsStorageTable)
	SettingsComponent.SetShouldRender(Id, EcsStorage.Settings, Value)
	SettingsComponent.MarkDirty(Id, EcsStorage)
end

--[=[
	Returns whether `Id` has an attached OOP object.
	@param Id number -- 1-based entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable -- Source ECS storage.
	@return boolean
]=]
function ComponentLibrary.HasOopObject(Id: number, EcsStorage: EcsTypes.EcsStorageTable): boolean
	return SettingsComponent.HasOopObject(Id, EcsStorage.Settings)
end

--[=[
	Writes `OopId` into `Id`'s settings bitfield and marks the entity dirty.
	@param OopId number -- Linked OOP pool ID.
	@param Id number -- 1-based entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable -- Target ECS storage.
]=]
function ComponentLibrary.SetOopId(OopId: number, Id: number, EcsStorage: EcsTypes.EcsStorageTable)
	SettingsComponent.WriteOopId(Id, EcsStorage.Settings, OopId)
	SettingsComponent.MarkDirty(Id, EcsStorage)
end

--[=[
	Reads the linked OOP pool ID for `Id`.
	@param Id number -- 1-based entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable -- Source ECS storage.
	@return number
]=]
function ComponentLibrary.GetOopId(Id: number, EcsStorage: EcsTypes.EcsStorageTable): number
	return SettingsComponent.ReadOopId(Id, EcsStorage.Settings)
end

--[=[
	Writes `ShapeId` into `Id`'s settings bitfield and marks the entity dirty.
	@param ShapeId number -- Procedural shape ID.
	@param Id number -- 1-based entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable -- Target ECS storage.
]=]
function ComponentLibrary.SetShapeId(ShapeId: number, Id: number, EcsStorage: EcsTypes.EcsStorageTable)
	SettingsComponent.WriteShapeId(Id, EcsStorage.Settings, ShapeId)
	SettingsComponent.MarkDirty(Id, EcsStorage)
end

--[=[
	Reads the procedural `ShapeId` for `Id`.
	@param Id number -- 1-based entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable -- Source ECS storage.
	@return number
]=]
function ComponentLibrary.GetShapeId(Id: number, EcsStorage: EcsTypes.EcsStorageTable): number
	return SettingsComponent.ReadShapeId(Id, EcsStorage.Settings)
end

--[=[
	Writes `TextureId` into `Id`'s settings bitfield and marks the entity dirty.
	@param TextureId number -- Registered texture ID.
	@param Id number -- 1-based entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable -- Target ECS storage.
]=]
function ComponentLibrary.SetTextureId(TextureId: number, Id: number, EcsStorage: EcsTypes.EcsStorageTable)
	SettingsComponent.WriteTextureId(Id, EcsStorage.Settings, TextureId)
	SettingsComponent.MarkDirty(Id, EcsStorage)
end

--[=[
	Reads the `TextureId` for `Id`.
	@param Id number -- 1-based entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable -- Source ECS storage.
	@return number
]=]
function ComponentLibrary.GetTextureId(Id: number, EcsStorage: EcsTypes.EcsStorageTable): number
	return SettingsComponent.ReadTextureId(Id, EcsStorage.Settings)
end

--[=[
	Writes the 6-bit cube `FaceMask` into `Id`'s settings bitfield and marks the entity dirty.
	@param FaceMask number -- 6-bit face visibility mask (`0..63`).
	@param Id number -- 1-based entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable -- Target ECS storage.
]=]
function ComponentLibrary.SetFaceMask(FaceMask: number, Id: number, EcsStorage: EcsTypes.EcsStorageTable)
	SettingsComponent.WriteFaceMask(Id, EcsStorage.Settings, FaceMask)
	SettingsComponent.MarkDirty(Id, EcsStorage)
end

--[=[
	Reads the 6-bit cube `FaceMask` (`0..63`) for `Id`.
	@param Id number -- 1-based entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable -- Source ECS storage.
	@return number
]=]
function ComponentLibrary.GetFaceMask(Id: number, EcsStorage: EcsTypes.EcsStorageTable): number
	return SettingsComponent.ReadFaceMask(Id, EcsStorage.Settings)
end

--[=[
	Sets or clears the `CastShadow` bit (`ShadowToggle`) for `Id` and marks the entity dirty.
	@param Enabled boolean -- Whether this entity casts planar shadows.
	@param Id number -- 1-based entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable -- Target ECS storage.
]=]
function ComponentLibrary.SetCastShadow(Enabled: boolean, Id: number, EcsStorage: EcsTypes.EcsStorageTable)
	SettingsComponent.SetCastShadow(Id, EcsStorage.Settings, Enabled)
	SettingsComponent.MarkDirty(Id, EcsStorage)
end

--[=[
	Reads whether `CastShadow` (`ShadowToggle`) is enabled for `Id`.
	@param Id number -- 1-based entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable -- Source ECS storage.
	@return boolean
]=]
function ComponentLibrary.GetCastShadow(Id: number, EcsStorage: EcsTypes.EcsStorageTable): boolean
	return SettingsComponent.GetCastShadow(Id, EcsStorage.Settings)
end

-- ============================================================================
-- 2. TRANSFORM, SIZE & VISUAL COMPONENTS
-- ============================================================================

--[=[
	Writes world position for `Id` and marks the entity dirty.
	@param PositionVector Vector3 -- World-space center position.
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
	SettingsComponent.MarkDirty(Id, EcsStorage)
end

--[=[
	Reads world position for `Id`.
	@param Id number -- 1-based entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable -- Source ECS storage.
	@return Vector3
]=]
function ComponentLibrary.ReadPositionComponent(Id: number, EcsStorage: EcsTypes.EcsStorageTable): Vector3
	return EcsBitfieldHelper.ReadVector3(EcsStorage.Position, (Id - 1) * POSITION_STRIDE)
end

--[=[
	Writes Euler orientation for `Id`.
	@param OrientationVector Vector3 -- Orientation in degrees.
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
	Reads Euler orientation for `Id`.
	@param Id number -- 1-based entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable -- Source ECS storage.
	@return Vector3
]=]
function ComponentLibrary.ReadOrientationComponent(Id: number, EcsStorage: EcsTypes.EcsStorageTable): Vector3
	return EcsBitfieldHelper.ReadVector3(EcsStorage.Orientation, (Id - 1) * ORIENTATION_STRIDE)
end

--[=[
	Writes orthonormal Right/Up/Look basis vectors for `Id` and marks the entity dirty.
	@param RightVector Vector3 -- Local +X axis.
	@param UpVector Vector3 -- Local +Y axis.
	@param LookVector Vector3 -- Local +Z / forward axis.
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
	const RX, RY, RZ = RightVector.X, RightVector.Y, RightVector.Z
	const UX, UY, UZ = UpVector.X, UpVector.Y, UpVector.Z
	const LX, LY, LZ = LookVector.X, LookVector.Y, LookVector.Z
	buffer.writef32(DirectionBuffer, Offset, RX)
	buffer.writef32(DirectionBuffer, Offset + 4, RY)
	buffer.writef32(DirectionBuffer, Offset + 8, RZ)
	buffer.writef32(DirectionBuffer, Offset + 12, UX)
	buffer.writef32(DirectionBuffer, Offset + 16, UY)
	buffer.writef32(DirectionBuffer, Offset + 20, UZ)
	buffer.writef32(DirectionBuffer, Offset + 24, LX)
	buffer.writef32(DirectionBuffer, Offset + 28, LY)
	buffer.writef32(DirectionBuffer, Offset + 32, LZ)
	SettingsComponent.SetIsAabb(
		Id, EcsStorage.Settings, SettingsComponent.IsIdentityBasis(RX, RY, RZ, UX, UY, UZ, LX, LY, LZ)
	)
	SettingsComponent.MarkDirty(Id, EcsStorage)
end

--[=[
	Returns whether `Id` currently uses the pure axis-aligned `(0, 0, 0)` AABB fast path (`bit 6`).

	@param Id number -- 1-based entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable -- Target ECS storage.
	@return boolean -- True when `IsAabb` is set.
]=]
function ComponentLibrary.IsAabb(Id: number, EcsStorage: EcsTypes.EcsStorageTable): boolean
	return SettingsComponent.IsAabb(Id, EcsStorage.Settings)
end

--[=[
	Explicitly sets or clears the `IsAabb` bit (`bit 6`) on `Id`.

	@param Value boolean -- Whether the entity is axis-aligned.
	@param Id number -- 1-based entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable -- Target ECS storage.
]=]
function ComponentLibrary.SetIsAabb(Value: boolean, Id: number, EcsStorage: EcsTypes.EcsStorageTable)
	SettingsComponent.SetIsAabb(Id, EcsStorage.Settings, Value)
	SettingsComponent.MarkDirty(Id, EcsStorage)
end

--[=[
	Reads Right/Up/Look basis vectors for `Id`.
	@param Id number -- 1-based entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable -- Source ECS storage.
	@return (Vector3, Vector3, Vector3)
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
	Writes full box extents for `Id` and marks the entity dirty.
	@param SizeVector Vector3 -- Full extents along X, Y, Z.
	@param Id number -- 1-based entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable -- Target ECS storage.
]=]
function ComponentLibrary.AddSizeComponent(SizeVector: Vector3, Id: number, EcsStorage: EcsTypes.EcsStorageTable)
	const SizeBuffer = EcsStorage.Size
	const Offset = (Id - 1) * SIZE_STRIDE
	buffer.writef32(SizeBuffer, Offset, SizeVector.X)
	buffer.writef32(SizeBuffer, Offset + 4, SizeVector.Y)
	buffer.writef32(SizeBuffer, Offset + 8, SizeVector.Z)
	SettingsComponent.MarkDirty(Id, EcsStorage)
end

--[=[
	Reads full box extents for `Id`.
	@param Id number -- 1-based entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable -- Source ECS storage.
	@return Vector3
]=]
function ComponentLibrary.ReadSizeComponent(Id: number, EcsStorage: EcsTypes.EcsStorageTable): Vector3
	return EcsBitfieldHelper.ReadVector3(EcsStorage.Size, (Id - 1) * SIZE_STRIDE)
end

--[=[
	Writes packed RGBA visual bytes for `Id` and marks the entity dirty.
	@param R number -- Red channel [0..255].
	@param G number -- Green channel [0..255].
	@param B number -- Blue channel [0..255].
	@param Id number -- 1-based entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable -- Target ECS storage.
	@param A number? -- Optional alpha [0..255].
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
	SettingsComponent.MarkDirty(Id, EcsStorage)
end

--[=[
	Reads unpacked R, G, B, A channels for `Id`.
	@param Id number -- 1-based entity ID.
	@param EcsStorage EcsTypes.EcsStorageTable -- Source ECS storage.
	@return (number, number, number, number)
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
