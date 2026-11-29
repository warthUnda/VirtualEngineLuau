--!strict
--!native
--!optimize 2

--[=[
	@class EntityVersionTracker
	Shadow-buffer component change detector tracking per-component version stamps
	(`Position`, `Size`, `Direction`, `Visual`, `Settings`) for delta replication.
]=]

const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const EcsConfigs = require(SharedFolder:WaitForChild("Configs"):WaitForChild("EcsConfigs"))
const ServerEcsStorage = require(script.Parent:WaitForChild("ServerEcsStorage"))

const COMPONENT_STRIDE = EcsConfigs.PositionStride :: number
const DIRECTION_STRIDE = EcsConfigs.DirectionStride :: number
const VISUAL_STRIDE = EcsConfigs.VisualStride :: number
const SETTINGS_STRIDE = EcsConfigs.SettingsStride :: number
const MAX_ENTITIES = EcsConfigs.MaxEntities :: number

const Storage = ServerEcsStorage.Storage
const PositionBuffer = Storage.Position
const SizeBuffer = Storage.Size
const DirectionsBuffer = Storage.Direction
const VisualBuffer = Storage.Visual
const SettingsBuffer = Storage.Settings
const ActiveFlags = Storage.ActiveFlags :: buffer
const DirtyFlags = Storage.DirtyFlags :: buffer
const VersionBuffer = Storage.VersionBuffer :: buffer

const ShadowPositions = buffer.create(MAX_ENTITIES * COMPONENT_STRIDE)
const ShadowSizes = buffer.create(MAX_ENTITIES * COMPONENT_STRIDE)
const ShadowDirections = buffer.create(MAX_ENTITIES * DIRECTION_STRIDE)
const ShadowVisuals = buffer.create(MAX_ENTITIES * VISUAL_STRIDE)
const ShadowSettings = buffer.create(MAX_ENTITIES * SETTINGS_STRIDE)

const PosVersions = buffer.create(MAX_ENTITIES * 4)
const SizeVersions = buffer.create(MAX_ENTITIES * 4)
const BasisVersions = buffer.create(MAX_ENTITIES * 4)
const VisualVersions = buffer.create(MAX_ENTITIES * 4)
const SettingsVersions = buffer.create(MAX_ENTITIES * 4)

local EntityVersionTracker = {
	MaxEntities = MAX_ENTITIES,
}

function EntityVersionTracker.SyncEntityVersions(EntityCount: number)
	const ClampedCount = math.clamp(math.floor(EntityCount), 0, MAX_ENTITIES) :: number
	for i = 1, ClampedCount do
		const FlagOffset = i - 1 :: number
		if buffer.readu8(ActiveFlags, FlagOffset) == 0 then
			continue
		end
		const DirtyState = buffer.readu8(DirtyFlags, FlagOffset) :: number
		const VersionOffset = FlagOffset * 4 :: number
		const CurrentVer = buffer.readu32(VersionBuffer, VersionOffset) :: number
		if DirtyState == 0 and CurrentVer > 0 then
			continue
		end

		const CompOffset = FlagOffset * COMPONENT_STRIDE :: number
		const DirOffset = FlagOffset * DIRECTION_STRIDE :: number
		const VisOffset = FlagOffset * VISUAL_STRIDE :: number
		const SetOffset = FlagOffset * SETTINGS_STRIDE :: number

		if DirtyState == 2 or CurrentVer == 0 then
			const SpawnVer = CurrentVer + 1 :: number
			buffer.copy(ShadowPositions, CompOffset, PositionBuffer, CompOffset, COMPONENT_STRIDE)
			buffer.copy(ShadowSizes, CompOffset, SizeBuffer, CompOffset, COMPONENT_STRIDE)
			buffer.copy(ShadowDirections, DirOffset, DirectionsBuffer, DirOffset, DIRECTION_STRIDE)
			buffer.writeu32(ShadowVisuals, VisOffset, buffer.readu32(VisualBuffer, VisOffset))
			buffer.writeu32(ShadowSettings, SetOffset, buffer.readu32(SettingsBuffer, SetOffset))
			buffer.writeu32(VersionBuffer, VersionOffset, SpawnVer)
			buffer.writeu32(PosVersions, VersionOffset, SpawnVer)
			buffer.writeu32(SizeVersions, VersionOffset, SpawnVer)
			buffer.writeu32(BasisVersions, VersionOffset, SpawnVer)
			buffer.writeu32(VisualVersions, VersionOffset, SpawnVer)
			buffer.writeu32(SettingsVersions, VersionOffset, SpawnVer)
			buffer.writeu8(DirtyFlags, FlagOffset, 0)
			continue
		end

		const NextVer = CurrentVer + 1 :: number
		local AnyChanged = false :: boolean

		if
			buffer.readu32(PositionBuffer, CompOffset) ~= buffer.readu32(ShadowPositions, CompOffset)
			or buffer.readu32(PositionBuffer, CompOffset + 4) ~= buffer.readu32(ShadowPositions, CompOffset + 4)
			or buffer.readu32(PositionBuffer, CompOffset + 8) ~= buffer.readu32(ShadowPositions, CompOffset + 8)
		then
			AnyChanged = true
			buffer.copy(ShadowPositions, CompOffset, PositionBuffer, CompOffset, COMPONENT_STRIDE)
			buffer.writeu32(PosVersions, VersionOffset, NextVer)
		end

		if
			buffer.readu32(SizeBuffer, CompOffset) ~= buffer.readu32(ShadowSizes, CompOffset)
			or buffer.readu32(SizeBuffer, CompOffset + 4) ~= buffer.readu32(ShadowSizes, CompOffset + 4)
			or buffer.readu32(SizeBuffer, CompOffset + 8) ~= buffer.readu32(ShadowSizes, CompOffset + 8)
		then
			AnyChanged = true
			buffer.copy(ShadowSizes, CompOffset, SizeBuffer, CompOffset, COMPONENT_STRIDE)
			buffer.writeu32(SizeVersions, VersionOffset, NextVer)
		end

		for DirByte = 0, 32, 4 do
			if buffer.readu32(DirectionsBuffer, DirOffset + DirByte) ~= buffer.readu32(ShadowDirections, DirOffset + DirByte) then
				AnyChanged = true
				buffer.copy(ShadowDirections, DirOffset, DirectionsBuffer, DirOffset, DIRECTION_STRIDE)
				buffer.writeu32(BasisVersions, VersionOffset, NextVer)
				break
			end
		end

		if buffer.readu32(VisualBuffer, VisOffset) ~= buffer.readu32(ShadowVisuals, VisOffset) then
			AnyChanged = true
			buffer.writeu32(ShadowVisuals, VisOffset, buffer.readu32(VisualBuffer, VisOffset))
			buffer.writeu32(VisualVersions, VersionOffset, NextVer)
		end

		if buffer.readu32(SettingsBuffer, SetOffset) ~= buffer.readu32(ShadowSettings, SetOffset) then
			AnyChanged = true
			buffer.writeu32(ShadowSettings, SetOffset, buffer.readu32(SettingsBuffer, SetOffset))
			buffer.writeu32(SettingsVersions, VersionOffset, NextVer)
		end

		buffer.writeu8(DirtyFlags, FlagOffset, 0)
		if AnyChanged then
			buffer.writeu32(VersionBuffer, VersionOffset, NextVer)
		end
	end
end

function EntityVersionTracker.GetEntityDeltaMask(EntityId: number, SentVersion: number): (number, number)
	if EntityId ~= EntityId or EntityId < 1 or EntityId > MAX_ENTITIES or EntityId % 1 ~= 0 then
		return 0, 0
	end
	const VersionOffset = (EntityId - 1) * 4 :: number
	const CurrentVer = buffer.readu32(VersionBuffer, VersionOffset) :: number
	if SentVersion == 0 then
		return 0x1F, CurrentVer
	end
	if SentVersion >= CurrentVer then
		return 0, CurrentVer
	end

	local Mask = 0 :: number
	if buffer.readu32(PosVersions, VersionOffset) > SentVersion then Mask += 1 end
	if buffer.readu32(SizeVersions, VersionOffset) > SentVersion then Mask += 2 end
	if buffer.readu32(BasisVersions, VersionOffset) > SentVersion then Mask += 4 end
	if buffer.readu32(VisualVersions, VersionOffset) > SentVersion then Mask += 8 end
	if buffer.readu32(SettingsVersions, VersionOffset) > SentVersion then Mask += 16 end
	return Mask, CurrentVer
end

return EntityVersionTracker
