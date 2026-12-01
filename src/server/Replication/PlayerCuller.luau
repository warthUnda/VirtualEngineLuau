--!strict
--!native
--!optimize 2

--[=[
	@class PlayerCuller
	Per-viewer server frustum + dominant-occluder culler and binary delta packet
	builder using `ReplicationCodec`, `ViewCulling`, and `ViewObserverCodec`.
]=]

const Players = game:GetService("Players") :: Players
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const ConfigsFolder = SharedFolder:WaitForChild("Configs")
const EcsConfigs = require(ConfigsFolder:WaitForChild("EcsConfigs"))
const CameraConfig = require(game:GetService("ReplicatedStorage"):WaitForChild("SharedGameplay"):WaitForChild("Configs"):WaitForChild("CameraConfig"))
const PlayerConfig = require(game:GetService("ReplicatedStorage"):WaitForChild("SharedGameplay"):WaitForChild("Configs"):WaitForChild("PlayerConfig"))
const ViewCulling = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Render"):WaitForChild("Culling"):WaitForChild("ViewCulling"))
const ViewObserverCodec = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Render"):WaitForChild("Culling"):WaitForChild("ViewObserverCodec"))
const ReplicationCodec = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Replication"):WaitForChild("ReplicationCodec"))
const ServerEcsStorage = require(script.Parent:WaitForChild("ServerEcsStorage"))
const EntityVersionTracker = require(script.Parent:WaitForChild("EntityVersionTracker"))

const MAX_ENTITIES = EcsConfigs.MaxEntities :: number
const COMPONENT_STRIDE = EcsConfigs.PositionStride :: number
const DEFAULT_SPAWN = PlayerConfig.PlayerDefaultSpawnPosition :: Vector3
const PLAYER_EYE_OFFSET = PlayerConfig.PlayerEyeOffset :: number
const DEFAULT_CAMERA_FOV = CameraConfig.DefaultCameraFOV :: number

export type PlayerDeltaState = {
	ClientReady: boolean,
	OriginX: number, OriginY: number, OriginZ: number,
	LookX: number, LookY: number, LookZ: number,
	UpX: number, UpY: number, UpZ: number,
	RightX: number, RightY: number, RightZ: number,
	ExtraBackPadding: number,
	FovDegrees: number,
	LastEntityCount: number,
	SentVersion: buffer,
}

const Storage = ServerEcsStorage.Storage
const PositionBuffer = Storage.Position
const SizeBuffer = Storage.Size
const SettingsBuffer = Storage.Settings
const ActiveFlags = Storage.ActiveFlags :: buffer
const StaticFlags = ServerEcsStorage.StaticFlags

const PlayerStates = {} :: { [Player]: PlayerDeltaState }
local ScratchPayload = buffer.create(
	ReplicationCodec.HeaderBytes + (PlayerConfig.MaxEntitiesPerReplicationPacket :: number) * ReplicationCodec.MaxRecordBytes
)
local ReplicationTick = 0 :: number

local PlayerCuller = {}

function PlayerCuller.GetOrCreateState(PlayerObject: Player, EntityCount: number): PlayerDeltaState
	local State = PlayerStates[PlayerObject]
	if not State then
		State = {
			ClientReady = false,
			OriginX = DEFAULT_SPAWN.X,
			OriginY = DEFAULT_SPAWN.Y + PLAYER_EYE_OFFSET,
			OriginZ = DEFAULT_SPAWN.Z,
			LookX = 0, LookY = 0, LookZ = -1,
			UpX = 0, UpY = 1, UpZ = 0,
			RightX = 1, RightY = 0, RightZ = 0,
			ExtraBackPadding = 0,
			FovDegrees = DEFAULT_CAMERA_FOV,
			LastEntityCount = EntityCount,
			SentVersion = buffer.create(MAX_ENTITIES * 4),
		}
		PlayerStates[PlayerObject] = State
	end
	return State
end

function PlayerCuller.RemovePlayerState(PlayerObject: Player)
	PlayerStates[PlayerObject] = nil
end

function PlayerCuller.MarkClientReady(PlayerObject: Player, EntityCount: number)
	if not PlayerObject:IsDescendantOf(Players) then
		return
	end
	const State = PlayerCuller.GetOrCreateState(PlayerObject, EntityCount)
	State.ClientReady = true
	State.LastEntityCount = EntityCount
	buffer.fill(State.SentVersion, 0, 0, MAX_ENTITIES * 4)
end

function PlayerCuller.IsClientReady(PlayerObject: Player): boolean
	const State = PlayerStates[PlayerObject]
	return State ~= nil and State.ClientReady
end

function PlayerCuller.UpdateObserver(PlayerObject: Player, PayloadBuffer: buffer, EntityCount: number): boolean
	const Valid, Decoded = ViewObserverCodec.UnpackAndValidateObserver(PayloadBuffer)
	if not Valid or not Decoded then
		return false
	end
	const State = PlayerCuller.GetOrCreateState(PlayerObject, EntityCount)
	State.OriginX, State.OriginY, State.OriginZ = Decoded.OriginX, Decoded.OriginY, Decoded.OriginZ
	State.LookX, State.LookY, State.LookZ = Decoded.LookX, Decoded.LookY, Decoded.LookZ
	State.UpX, State.UpY, State.UpZ = Decoded.UpX, Decoded.UpY, Decoded.UpZ
	State.RightX, State.RightY, State.RightZ = Decoded.RightX, Decoded.RightY, Decoded.RightZ
	State.ExtraBackPadding = Decoded.ExtraBackPadding
	State.FovDegrees = Decoded.FovDegrees
	return true
end

function PlayerCuller.CullObjects(PlayerObject: Player, SkipVersionSync: boolean?): buffer?
	-- read live so changes made through the Player facade apply on the next packet
	const MaxEntitiesPerPacket = PlayerConfig.MaxEntitiesPerReplicationPacket :: number
	const StreamRadius = PlayerConfig.StaticStreamRadius :: number
	const StreamRadiusSq = StreamRadius * StreamRadius :: number
	const PacketBytes = ReplicationCodec.HeaderBytes + MaxEntitiesPerPacket * ReplicationCodec.MaxRecordBytes :: number
	if buffer.len(ScratchPayload) ~= PacketBytes then
		ScratchPayload = buffer.create(PacketBytes)
	end
	const EntityCount = math.min(ServerEcsStorage.GetEntityCount(), MAX_ENTITIES) :: number
	const State = PlayerCuller.GetOrCreateState(PlayerObject, EntityCount)
	const ScanUpper = math.min(math.max(EntityCount, State.LastEntityCount), MAX_ENTITIES) :: number
	if ScanUpper <= 0 then
		State.LastEntityCount = 0
		return nil
	end

	if EntityCount > 0 then
		if not SkipVersionSync then
			EntityVersionTracker.SyncEntityVersions(EntityCount)
		end
		ViewCulling.UpdateObserverFromVectors(
			State.OriginX, State.OriginY, State.OriginZ,
			State.LookX, State.LookY, State.LookZ,
			State.UpX, State.UpY, State.UpZ,
			State.RightX, State.RightY, State.RightZ,
			State.ExtraBackPadding, State.FovDegrees
		)
		ViewCulling.PrepassDominantOccluder(EntityCount, PositionBuffer, SizeBuffer, SettingsBuffer)
	end

	const SentVersion = State.SentVersion
	const OriginX, OriginY, OriginZ = State.OriginX, State.OriginY, State.OriginZ
	local WriteOffset = ReplicationCodec.HeaderBytes :: number
	local PackedCount = 0 :: number
	local Overflowed = false :: boolean

	for i = 1, ScanUpper do
		const FlagOffset = i - 1 :: number
		const VersionOffset = FlagOffset * 4 :: number
		const SentVer = buffer.readu32(SentVersion, VersionOffset) :: number

		if i > EntityCount or buffer.readu8(ActiveFlags, FlagOffset) == 0 then
			if SentVer > 0 then
				if PackedCount >= MaxEntitiesPerPacket then
					Overflowed = true
					break
				end
				buffer.writeu32(SentVersion, VersionOffset, 0)
				WriteOffset = ReplicationCodec.WriteDespawnRecord(ScratchPayload, WriteOffset, i)
				PackedCount += 1
			end
			continue
		end

		const IsStatic = buffer.readu8(StaticFlags, FlagOffset) == 1
		if IsStatic then
			if SentVer > 0 then
				const Mask = EntityVersionTracker.GetEntityDeltaMask(i, SentVer)
				if Mask == 0 then
					continue
				end
			else
				const PosOff = FlagOffset * COMPONENT_STRIDE :: number
				const Dx = buffer.readf32(PositionBuffer, PosOff) - OriginX :: number
				const Dy = buffer.readf32(PositionBuffer, PosOff + 4) - OriginY :: number
				const Dz = buffer.readf32(PositionBuffer, PosOff + 8) - OriginZ :: number
				if Dx * Dx + Dy * Dy + Dz * Dz > StreamRadiusSq then
					continue
				end
			end
		elseif ViewCulling.IsEntityCulled(i, PositionBuffer, SizeBuffer) then
			continue
		end

		const Mask, CurrentVer = EntityVersionTracker.GetEntityDeltaMask(i, SentVer)
		if Mask == 0 then
			continue
		end
		if PackedCount >= MaxEntitiesPerPacket then
			Overflowed = true
			break
		end

		buffer.writeu32(SentVersion, VersionOffset, CurrentVer)
		WriteOffset = ReplicationCodec.WriteEntityRecord(ScratchPayload, WriteOffset, Storage, i, Mask)
		PackedCount += 1
	end

	if not Overflowed then
		State.LastEntityCount = EntityCount
	end
	if PackedCount == 0 then
		return nil
	end

	ReplicationTick += 1
	return ReplicationCodec.FinalizePacket(ScratchPayload, WriteOffset, PackedCount, EntityCount, ReplicationTick)
end

return PlayerCuller
