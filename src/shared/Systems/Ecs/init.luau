--!strict
--!optimize 2

--[=[
	@class SettingsComponent
	Contiguous ECS `Settings` bitfield accessors, stable-slot `O(1)` lifecycle,
	and flat-buffer `EcsStorageTable` factory.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")

-- Libraries --
const EcsConfigs = require(SharedFolder:WaitForChild("Configs"):WaitForChild("EcsConfigs"))
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const EcsBitfieldHelper = require(script:WaitForChild("EcsBitfieldHelper"))

-- Configs --
const SETTINGS_STRIDE = EcsConfigs.SettingsStride :: number
const VISUAL_STRIDE = EcsConfigs.VisualStride :: number
const POSITION_STRIDE = EcsConfigs.PositionStride :: number
const ORIENTATION_STRIDE = EcsConfigs.OrientationStride :: number
const DIRECTION_STRIDE = EcsConfigs.DirectionStride :: number
const SIZE_STRIDE = EcsConfigs.SizeStride :: number
const DEFAULT_MAX_ENTITIES = EcsConfigs.MaxEntities :: number

const ALIVE_BIT = 0 :: number
const SHOULD_RENDER_BIT = 1 :: number
const HAS_OOP_BIT = 2 :: number

const SHAPE_ID_BIT_OFFSET = 3 :: number
const SHAPE_ID_BIT_COUNT = 3 :: number
const MAX_SHAPE_ID = bit32.lshift(1, SHAPE_ID_BIT_COUNT) - 1 :: number

const IS_AABB_BIT = 6 :: number
const IS_AABB_MASK = bit32.lshift(1, IS_AABB_BIT) :: number

const TEXTURE_ID_BIT_OFFSET = EcsConfigs.TextureIdBitOffset :: number
const TEXTURE_ID_BIT_COUNT = EcsConfigs.TextureIdBitCount :: number
const MAX_TEXTURE_ID = (bit32.lshift(1, TEXTURE_ID_BIT_COUNT) - 1) :: number

const FACE_MASK_BIT_OFFSET = EcsConfigs.FaceMaskBitOffset :: number
const FACE_MASK_BIT_COUNT = EcsConfigs.FaceMaskBitCount :: number
const FACE_FRONT_MASK = 0x01 :: number
const FACE_BACK_MASK = 0x02 :: number
const FACE_TOP_MASK = 0x04 :: number
const FACE_BOTTOM_MASK = 0x08 :: number
const FACE_RIGHT_MASK = 0x10 :: number
const FACE_LEFT_MASK = 0x20 :: number
const ALL_FACES_MASK = (bit32.lshift(1, FACE_MASK_BIT_COUNT) - 1) :: number

const CAST_SHADOW_BIT = EcsConfigs.CastShadowBit :: number
const CAST_SHADOW_MASK = bit32.lshift(1, CAST_SHADOW_BIT) :: number

const OOP_ID_BIT_OFFSET = EcsConfigs.OopIdBitOffset :: number
const OOP_ID_BIT_COUNT = EcsConfigs.OopIdBitCount :: number
const MAX_OOP_OBJECTS = (bit32.lshift(1, OOP_ID_BIT_COUNT) - 1) :: number

const ALIVE_MASK = bit32.lshift(1, ALIVE_BIT) :: number
const SHOULD_RENDER_MASK = bit32.lshift(1, SHOULD_RENDER_BIT) :: number
const HAS_OOP_MASK = bit32.lshift(1, HAS_OOP_BIT) :: number
const RENDER_MASK = bit32.bor(ALIVE_MASK, SHOULD_RENDER_MASK) :: number

const FLAGS_MASK = bit32.lshift(1, OOP_ID_BIT_OFFSET) - 1 :: number
const OOP_LINK_MASK = bit32.bor(bit32.band(bit32.bnot(FLAGS_MASK), 0xFFFFFFFF), HAS_OOP_MASK) :: number
const DEFAULT_SETTINGS = bit32.bor(
	RENDER_MASK,
	IS_AABB_MASK,
	bit32.lshift(ALL_FACES_MASK, FACE_MASK_BIT_OFFSET),
	CAST_SHADOW_MASK
) :: number

-- Tables --
local SettingsComponent = {}

SettingsComponent.AliveMask = ALIVE_MASK
SettingsComponent.ShouldRenderMask = SHOULD_RENDER_MASK
SettingsComponent.HasOopMask = HAS_OOP_MASK
SettingsComponent.RenderMask = RENDER_MASK
SettingsComponent.ShapeIdBitOffset = SHAPE_ID_BIT_OFFSET
SettingsComponent.ShapeIdBitCount = SHAPE_ID_BIT_COUNT
SettingsComponent.MaxShapeId = MAX_SHAPE_ID
SettingsComponent.IsAabbBit = IS_AABB_BIT
SettingsComponent.IsAabbMask = IS_AABB_MASK
SettingsComponent.TextureIdBitOffset = TEXTURE_ID_BIT_OFFSET
SettingsComponent.TextureIdBitCount = TEXTURE_ID_BIT_COUNT
SettingsComponent.MaxTextureId = MAX_TEXTURE_ID
SettingsComponent.FaceMaskBitOffset = FACE_MASK_BIT_OFFSET
SettingsComponent.FaceMaskBitCount = FACE_MASK_BIT_COUNT
SettingsComponent.FaceFrontMask = FACE_FRONT_MASK
SettingsComponent.FaceBackMask = FACE_BACK_MASK
SettingsComponent.FaceTopMask = FACE_TOP_MASK
SettingsComponent.FaceBottomMask = FACE_BOTTOM_MASK
SettingsComponent.FaceRightMask = FACE_RIGHT_MASK
SettingsComponent.FaceLeftMask = FACE_LEFT_MASK
SettingsComponent.AllFacesMask = ALL_FACES_MASK
SettingsComponent.CastShadowBit = CAST_SHADOW_BIT
SettingsComponent.CastShadowMask = CAST_SHADOW_MASK

-- Functions --

-- ============================================================================
-- 1. SETTINGS REGISTER BITFIELD ACCESSORS
-- ============================================================================

--[=[
	Initializes or overwrites non-OOP flag bits on an entity `Settings` word.

	@param Id number -- 1-based entity ID.
	@param BitfieldBuffer buffer -- Target settings buffer.
	@param Bitfield number? -- Optional explicit flag word (defaults to Alive + ShouldRender).
]=]
function SettingsComponent.WriteSettings(Id: number, BitfieldBuffer: buffer, Bitfield: number?)
	local Flags = bit32.band(Bitfield or DEFAULT_SETTINGS, FLAGS_MASK) :: number
	const Kept = bit32.band(EcsBitfieldHelper.ReadRaw(Id, BitfieldBuffer), OOP_LINK_MASK) :: number
	Flags = bit32.band(Flags, bit32.bnot(HAS_OOP_MASK))
	EcsBitfieldHelper.WriteRaw(Id, BitfieldBuffer, bit32.bor(Flags, Kept))
end

--[=[
	Reads the full 32-bit `Settings` word for `Id`.

	@param Id number -- 1-based entity ID.
	@param BitfieldBuffer buffer -- Target settings buffer.
	@return number -- Unsigned 32-bit settings word.
]=]
function SettingsComponent.ReadSettings(Id: number, BitfieldBuffer: buffer): number
	return EcsBitfieldHelper.ReadRaw(Id, BitfieldBuffer)
end

--[=[
	Zeroes the entire 32-bit `Settings` word for `Id`.

	@param Id number -- 1-based entity ID.
	@param BitfieldBuffer buffer -- Target settings buffer.
]=]
function SettingsComponent.ClearSettings(Id: number, BitfieldBuffer: buffer)
	EcsBitfieldHelper.WriteRaw(Id, BitfieldBuffer, 0)
end

--[=[
	Returns whether `ALIVE_BIT` is set on `Id`.

	@param Id number -- 1-based entity ID.
	@param BitfieldBuffer buffer -- Target settings buffer.
	@return boolean -- True when entity slot is alive.
]=]
function SettingsComponent.IsAlive(Id: number, BitfieldBuffer: buffer): boolean
	return bit32.band(EcsBitfieldHelper.ReadRaw(Id, BitfieldBuffer), ALIVE_MASK) ~= 0
end

--[=[
	Returns whether both `ALIVE_BIT` and `SHOULD_RENDER_BIT` are set on `Id`.

	@param Id number -- 1-based entity ID.
	@param BitfieldBuffer buffer -- Target settings buffer.
	@return boolean -- True when entity is renderable.
]=]
function SettingsComponent.ShouldRender(Id: number, BitfieldBuffer: buffer): boolean
	const Raw = EcsBitfieldHelper.ReadRaw(Id, BitfieldBuffer)
	return bit32.band(Raw, RENDER_MASK) == RENDER_MASK
end

--[=[
	Toggles `SHOULD_RENDER_BIT` on `Id`.

	@param Id number -- 1-based entity ID.
	@param BitfieldBuffer buffer -- Target settings buffer.
	@param Value boolean -- Desired visibility state.
]=]
function SettingsComponent.SetShouldRender(Id: number, BitfieldBuffer: buffer, Value: boolean)
	local Raw = EcsBitfieldHelper.ReadRaw(Id, BitfieldBuffer) :: number
	if Value then
		Raw = bit32.bor(Raw, SHOULD_RENDER_MASK)
	else
		Raw = bit32.band(Raw, bit32.bnot(SHOULD_RENDER_MASK))
	end
	EcsBitfieldHelper.WriteRaw(Id, BitfieldBuffer, Raw)
end

--[=[
	Returns whether `HAS_OOP_BIT` is set on `Id`.

	@param Id number -- 1-based entity ID.
	@param BitfieldBuffer buffer -- Target settings buffer.
	@return boolean -- True when linked to an OOP object.
]=]
function SettingsComponent.HasOopObject(Id: number, BitfieldBuffer: buffer): boolean
	return bit32.band(EcsBitfieldHelper.ReadRaw(Id, BitfieldBuffer), HAS_OOP_MASK) ~= 0
end

--[=[
	Writes `ShapeId` (`0..15`) into bits `3..6`.

	@param Id number -- 1-based entity ID.
	@param BitfieldBuffer buffer -- Target settings buffer.
	@param ShapeId number -- Mesh shape ID (`0..15`).
]=]
function SettingsComponent.WriteShapeId(Id: number, BitfieldBuffer: buffer, ShapeId: number)
	const CleanShapeId = EcsBitfieldHelper.SanitizeUInt(ShapeId, MAX_SHAPE_ID)
	const Updated = bit32.replace(
		EcsBitfieldHelper.ReadRaw(Id, BitfieldBuffer),
		CleanShapeId,
		SHAPE_ID_BIT_OFFSET,
		SHAPE_ID_BIT_COUNT
	)
	EcsBitfieldHelper.WriteRaw(Id, BitfieldBuffer, Updated)
end

--[=[
	Reads `ShapeId` (`0..15`) from bits `3..6`.

	@param Id number -- 1-based entity ID.
	@param BitfieldBuffer buffer -- Target settings buffer.
	@return number -- Mesh shape ID.
]=]
function SettingsComponent.ReadShapeId(Id: number, BitfieldBuffer: buffer): number
	return bit32.extract(EcsBitfieldHelper.ReadRaw(Id, BitfieldBuffer), SHAPE_ID_BIT_OFFSET, SHAPE_ID_BIT_COUNT)
end

--[=[
	Writes `TextureId` (`0..255`) into bits `7..14` with `NaN`/bounds clamping.

	@param Id number -- 1-based entity ID.
	@param BitfieldBuffer buffer -- Target settings buffer.
	@param TextureId number -- Texture registry ID (`0` = untextured).
]=]
function SettingsComponent.WriteTextureId(Id: number, BitfieldBuffer: buffer, TextureId: number)
	const CleanTextureId = EcsBitfieldHelper.SanitizeUInt(TextureId, MAX_TEXTURE_ID)
	const Updated = bit32.replace(
		EcsBitfieldHelper.ReadRaw(Id, BitfieldBuffer),
		CleanTextureId,
		TEXTURE_ID_BIT_OFFSET,
		TEXTURE_ID_BIT_COUNT
	)
	EcsBitfieldHelper.WriteRaw(Id, BitfieldBuffer, Updated)
end

--[=[
	Reads `TextureId` (`0..255`) from bits `7..14` for `Id`.

	@param Id number -- 1-based entity ID.
	@param BitfieldBuffer buffer -- Target settings buffer.
	@return number -- Texture registry ID (`0` = untextured).
]=]
function SettingsComponent.ReadTextureId(Id: number, BitfieldBuffer: buffer): number
	return bit32.extract(EcsBitfieldHelper.ReadRaw(Id, BitfieldBuffer), TEXTURE_ID_BIT_OFFSET, TEXTURE_ID_BIT_COUNT)
end

--[=[
	Extracts `TextureId` (`0..255`) directly from an already-loaded `Settings` word.

	@param RawSettings number -- Unsigned 32-bit settings register.
	@return number -- Texture registry ID (`0` = untextured).
]=]
function SettingsComponent.ExtractTextureId(RawSettings: number): number
	return bit32.extract(RawSettings, TEXTURE_ID_BIT_OFFSET, TEXTURE_ID_BIT_COUNT)
end

--[=[
	Writes the 6-bit cube `FaceMask` (`0..63`) into bits `15..20`.

	@param Id number -- 1-based entity ID.
	@param BitfieldBuffer buffer -- Target settings buffer.
	@param FaceMask number -- 6-bit face visibility mask (`+Z,-Z,+Y,-Y,+X,-X`).
]=]
function SettingsComponent.WriteFaceMask(Id: number, BitfieldBuffer: buffer, FaceMask: number)
	const CleanMask = EcsBitfieldHelper.SanitizeUInt(FaceMask, ALL_FACES_MASK)
	const Updated = bit32.replace(
		EcsBitfieldHelper.ReadRaw(Id, BitfieldBuffer),
		CleanMask,
		FACE_MASK_BIT_OFFSET,
		FACE_MASK_BIT_COUNT
	)
	EcsBitfieldHelper.WriteRaw(Id, BitfieldBuffer, Updated)
end

--[=[
	Reads the 6-bit cube `FaceMask` (`0..63`) from bits `15..20`.

	@param Id number -- 1-based entity ID.
	@param BitfieldBuffer buffer -- Target settings buffer.
	@return number -- 6-bit face visibility mask.
]=]
function SettingsComponent.ReadFaceMask(Id: number, BitfieldBuffer: buffer): number
	return bit32.extract(EcsBitfieldHelper.ReadRaw(Id, BitfieldBuffer), FACE_MASK_BIT_OFFSET, FACE_MASK_BIT_COUNT)
end

--[=[
	Toggles the `CastShadow` bit (`bit 21`) on `Id`.

	@param Id number -- 1-based entity ID.
	@param BitfieldBuffer buffer -- Target settings buffer.
	@param Enabled boolean -- Whether this entity casts planar shadows.
]=]
function SettingsComponent.SetCastShadow(Id: number, BitfieldBuffer: buffer, Enabled: boolean)
	const Raw = EcsBitfieldHelper.ReadRaw(Id, BitfieldBuffer) :: number
	EcsBitfieldHelper.WriteRaw(
		Id, BitfieldBuffer, if Enabled then bit32.bor(Raw, CAST_SHADOW_MASK) else bit32.band(Raw, bit32.bnot(CAST_SHADOW_MASK))
	)
end

--[=[
	Returns whether the `CastShadow` bit (`bit 21`) is set on `Id`.

	@param Id number -- 1-based entity ID.
	@param BitfieldBuffer buffer -- Target settings buffer.
	@return boolean -- True when shadow casting is enabled.
]=]
function SettingsComponent.GetCastShadow(Id: number, BitfieldBuffer: buffer): boolean
	return bit32.btest(EcsBitfieldHelper.ReadRaw(Id, BitfieldBuffer), CAST_SHADOW_MASK)
end

--[=[
	Returns whether `(RX..LZ)` equals the canonical identity `(1,0,0),(0,1,0),(0,0,-1)` AABB basis within `1e-5`.

	@param RX number -- Right axis X component.
	@param RY number -- Right axis Y component.
	@param RZ number -- Right axis Z component.
	@param UX number -- Up axis X component.
	@param UY number -- Up axis Y component.
	@param UZ number -- Up axis Z component.
	@param LX number -- Look axis X component.
	@param LY number -- Look axis Y component.
	@param LZ number -- Look axis Z component.
	@return boolean -- True when basis matches identity within `1e-5`.
]=]
function SettingsComponent.IsIdentityBasis(
	RX: number, RY: number, RZ: number, UX: number, UY: number, UZ: number, LX: number, LY: number, LZ: number
): boolean
	return math.abs(RX - 1) <= 1e-5
		and math.abs(UY - 1) <= 1e-5
		and math.abs(LZ + 1) <= 1e-5
		and math.abs(RY) <= 1e-5
		and math.abs(RZ) <= 1e-5
		and math.abs(UX) <= 1e-5
		and math.abs(UZ) <= 1e-5
		and math.abs(LX) <= 1e-5
		and math.abs(LY) <= 1e-5
end

--[=[
	Sets or clears the `IsAabb` bit (`bit 6`) on `Id`.

	@param Id number -- 1-based entity ID.
	@param BitfieldBuffer buffer -- Target settings buffer.
	@param IsAabb boolean -- Whether the entity uses the identity AABB basis.
]=]
function SettingsComponent.SetIsAabb(Id: number, BitfieldBuffer: buffer, IsAabb: boolean)
	const Raw = EcsBitfieldHelper.ReadRaw(Id, BitfieldBuffer) :: number
	EcsBitfieldHelper.WriteRaw(
		Id, BitfieldBuffer, if IsAabb then bit32.bor(Raw, IS_AABB_MASK) else bit32.band(Raw, bit32.bnot(IS_AABB_MASK))
	)
end

--[=[
	Returns whether the `IsAabb` bit (`bit 6`) is set on `Id`.

	@param Id number -- 1-based entity ID.
	@param BitfieldBuffer buffer -- Target settings buffer.
	@return boolean -- True when `IsAabb` is enabled.
]=]
function SettingsComponent.IsAabb(Id: number, BitfieldBuffer: buffer): boolean
	return bit32.btest(EcsBitfieldHelper.ReadRaw(Id, BitfieldBuffer), IS_AABB_MASK)
end

--[=[
	Writes `OopId` (`0..1023`) into bits `22..31` and updates `HAS_OOP_BIT`.

	@param Id number -- 1-based entity ID.
	@param BitfieldBuffer buffer -- Target settings buffer.
	@param OopId number -- Linked OOP slot ID (`0` clears link).
]=]
function SettingsComponent.WriteOopId(Id: number, BitfieldBuffer: buffer, OopId: number)
	const CleanOopId = EcsBitfieldHelper.SanitizeUInt(OopId, MAX_OOP_OBJECTS)
	local Updated = bit32.replace(
		EcsBitfieldHelper.ReadRaw(Id, BitfieldBuffer),
		CleanOopId,
		OOP_ID_BIT_OFFSET,
		OOP_ID_BIT_COUNT
	) :: number
	if CleanOopId ~= 0 then
		Updated = bit32.bor(Updated, HAS_OOP_MASK)
	else
		Updated = bit32.band(Updated, bit32.bnot(HAS_OOP_MASK))
	end
	EcsBitfieldHelper.WriteRaw(Id, BitfieldBuffer, Updated)
end

--[=[
	Reads `OopId` (`0..1023`) from bits `22..31` when `HAS_OOP_BIT` is active.

	@param Id number -- 1-based entity ID.
	@param BitfieldBuffer buffer -- Target settings buffer.
	@return number -- Linked OOP slot ID (`0` when unlinked).
]=]
function SettingsComponent.ReadOopId(Id: number, BitfieldBuffer: buffer): number
	const Raw = EcsBitfieldHelper.ReadRaw(Id, BitfieldBuffer)
	if bit32.band(Raw, HAS_OOP_MASK) == 0 then
		return 0
	end
	return bit32.extract(Raw, OOP_ID_BIT_OFFSET, OOP_ID_BIT_COUNT)
end

-- ============================================================================
-- 2. FLAT-BUFFER STORAGE FACTORY & STABLE-SLOT LIFECYCLE
-- ============================================================================

--[=[
	Creates an isolated flat-buffer `EcsStorageTable` with `O(1)` free-slot and dirty/version metadata.

	@param MaxEntitiesOverride number? -- Optional capacity override (defaults to `EcsConfigs.MaxEntities`).
	@return EcsTypes.EcsStorageTable -- Fresh contiguous ECS storage table.
]=]
function SettingsComponent.CreateStorage(MaxEntitiesOverride: number?): EcsTypes.EcsStorageTable
	const Capacity = math.max(1, math.floor(MaxEntitiesOverride or DEFAULT_MAX_ENTITIES)) :: number
	const DirectionBuf = buffer.create(Capacity * DIRECTION_STRIDE)
	buffer.writef32(DirectionBuf, 0, 1)
	buffer.writef32(DirectionBuf, 16, 1)
	buffer.writef32(DirectionBuf, 32, -1)
	local FilledBytes = DIRECTION_STRIDE :: number
	const TotalDirBytes = Capacity * DIRECTION_STRIDE :: number
	while FilledBytes < TotalDirBytes do
		const CopyBytes = math.min(FilledBytes, TotalDirBytes - FilledBytes) :: number
		buffer.copy(DirectionBuf, FilledBytes, DirectionBuf, 0, CopyBytes)
		FilledBytes += CopyBytes
	end

	return {
		Settings = buffer.create(Capacity * SETTINGS_STRIDE),
		Position = buffer.create(Capacity * POSITION_STRIDE),
		Orientation = buffer.create(Capacity * ORIENTATION_STRIDE),
		Direction = DirectionBuf,
		Size = buffer.create(Capacity * SIZE_STRIDE),
		Visual = buffer.create(Capacity * VISUAL_STRIDE),
		ActiveFlags = buffer.create(Capacity),
		DirtyFlags = buffer.create(Capacity),
		VersionBuffer = buffer.create(Capacity * 4),
		FreeSlots = buffer.create(Capacity * 4),
		FreeCount = 0,
		EntityCount = 0,
		ActiveEntityCount = 0,
		MutationRevision = 0,
		OopLinker = nil,
	}
end

--[=[
	Marks an entity dirty and increments its monotonic `u32` version counter and storage revision.

	@param Id number -- 1-based entity ID.
	@param Storage EcsTypes.EcsStorageTable -- Target ECS storage.
]=]
function SettingsComponent.MarkDirty(Id: number, Storage: EcsTypes.EcsStorageTable)
	const ZeroIdx = Id - 1
	const DirtyFlags = Storage.DirtyFlags
	if DirtyFlags and ZeroIdx >= 0 and ZeroIdx < buffer.len(DirtyFlags) and buffer.readu8(DirtyFlags, ZeroIdx) == 0 then
		buffer.writeu8(DirtyFlags, ZeroIdx, 1)
	end
	const VersionBuf = Storage.VersionBuffer
	if VersionBuf and ZeroIdx >= 0 and (ZeroIdx + 1) * 4 <= buffer.len(VersionBuf) then
		const VOff = ZeroIdx * 4
		buffer.writeu32(VersionBuf, VOff, buffer.readu32(VersionBuf, VOff) + 1)
	end
	Storage.MutationRevision = (Storage.MutationRevision or 0) + 1
end

--[=[
	Allocates a stable 1-based `EntityId` in `O(1)` time from `FreeSlots` or high-water `EntityCount`.

	@param Storage EcsTypes.EcsStorageTable -- Target ECS storage.
	@return number -- Allocated `EntityId`, or `0` if full.
]=]
function SettingsComponent.AllocateEntity(Storage: EcsTypes.EcsStorageTable): number
	const Capacity = buffer.len(Storage.Settings) // SETTINGS_STRIDE
	const FreeSlots = Storage.FreeSlots
	const FreeCount = (Storage.FreeCount or 0) :: number
	local Id = 0 :: number

	if FreeSlots and FreeCount > 0 then
		const NewFreeCount = FreeCount - 1
		Id = buffer.readu32(FreeSlots, NewFreeCount * 4)
		Storage.FreeCount = NewFreeCount
	else
		const NextCount = (Storage.EntityCount or 0) + 1
		if NextCount > Capacity then
			return 0
		end
		Id = NextCount
		Storage.EntityCount = NextCount
	end

	const ZeroIdx = Id - 1
	EcsBitfieldHelper.WriteRaw(Id, Storage.Settings, DEFAULT_SETTINGS)
	const ActiveFlags = Storage.ActiveFlags
	if ActiveFlags then
		buffer.writeu8(ActiveFlags, ZeroIdx, 1)
	end
	Storage.ActiveEntityCount = (Storage.ActiveEntityCount or 0) + 1
	SettingsComponent.MarkDirty(Id, Storage)
	return Id
end

--[=[
	Despawns a 1-based `EntityId` in `O(1)` time without moving other entity slots.

	@param Id number -- 1-based entity ID.
	@param Storage EcsTypes.EcsStorageTable -- Target ECS storage.
	@return boolean -- True when an active entity was removed.
]=]
function SettingsComponent.DespawnEntity(Id: number, Storage: EcsTypes.EcsStorageTable): boolean
	const Capacity = buffer.len(Storage.Settings) // SETTINGS_STRIDE
	if Id < 1 or Id > Capacity then
		return false
	end
	if not SettingsComponent.IsAlive(Id, Storage.Settings) then
		return false
	end

	const AttachedLinker = Storage.OopLinker :: any
	if AttachedLinker and type(AttachedLinker.RemoveOopObjectFromEcs) == "function" then
		AttachedLinker:RemoveOopObjectFromEcs(Id, Storage)
	end

	EcsBitfieldHelper.WriteRaw(Id, Storage.Settings, 0)
	const SizeOff = (Id - 1) * SIZE_STRIDE
	buffer.writef32(Storage.Size, SizeOff, 0)
	buffer.writef32(Storage.Size, SizeOff + 4, 0)
	buffer.writef32(Storage.Size, SizeOff + 8, 0)

	const ActiveFlags = Storage.ActiveFlags
	if ActiveFlags then
		buffer.writeu8(ActiveFlags, Id - 1, 0)
	end
	Storage.ActiveEntityCount = math.max(0, (Storage.ActiveEntityCount or 1) - 1)
	SettingsComponent.MarkDirty(Id, Storage)

	const HighWater = (Storage.EntityCount or 0) :: number
	const FreeSlots = Storage.FreeSlots
	if FreeSlots then
		const FreeCount = (Storage.FreeCount or 0) :: number
		buffer.writeu32(FreeSlots, FreeCount * 4, Id)
		Storage.FreeCount = FreeCount + 1
	elseif Id == HighWater then
		Storage.EntityCount = HighWater - 1
	end

	return true
end

SettingsComponent.FreeEntity = SettingsComponent.DespawnEntity

return SettingsComponent
