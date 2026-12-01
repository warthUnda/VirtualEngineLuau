--!strict
--!native
--!optimize 2

--[=[
	@class ReplicationFacade
	Gameplay-facing facade over `Shared.Systems.Replication.ReplicationCodec`,
	`ViewObserverCodec`, and `EcsConfigs.ReplicationEnabled`.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const ConfigsFolder = SharedFolder:WaitForChild("Configs")
const SystemsFolder = SharedFolder:WaitForChild("Systems")

-- Libraries --
const EcsConfigs = require(ConfigsFolder:WaitForChild("EcsConfigs"))
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const ReplicationCodec = require(SystemsFolder:WaitForChild("Replication"):WaitForChild("ReplicationCodec"))
const ViewObserverCodec = require(SystemsFolder:WaitForChild("Render"):WaitForChild("Culling"):WaitForChild("ViewObserverCodec"))

-- Configs --
const REPLICATION_ENABLED = EcsConfigs.ReplicationEnabled :: boolean

export type ReceiverState = ReplicationCodec.ReceiverState
export type ObserverSnapshot = ViewObserverCodec.ObserverSnapshot

-- Tables --
local Replication = {
	HeaderBytes = ReplicationCodec.HeaderBytes,
	MaxRecordBytes = ReplicationCodec.MaxRecordBytes,
	MaskDespawn = ReplicationCodec.MaskDespawn,
	MaskFullSpawn = ReplicationCodec.MaskFullSpawn,
	ObserverPayloadBytes = ViewObserverCodec.ObserverPayloadBytes,
}

-- Functions --

-- ============================================================================
-- 1. MODE & WIRE PACKET CODEC
-- ============================================================================

--[=[
	Returns whether server-authoritative ECS replication mode is enabled in `EcsConfigs`.

	@return boolean -- True when replication mode is active.
]=]
function Replication.IsEnabled(): boolean
	return REPLICATION_ENABLED
end

--[=[
	Creates client delta receiver state bound to `Storage` and `LocalUserId`.

	@param Storage EcsTypes.EcsStorageTable -- Target client ECS storage.
	@param LocalUserId number -- Local player UserId (`0` in offline tests).
	@return ReceiverState -- Initialized receiver mapping state.
]=]
function Replication.CreateReceiverState(Storage: EcsTypes.EcsStorageTable, LocalUserId: number): ReceiverState
	return ReplicationCodec.CreateReceiverState(Storage, LocalUserId)
end

--[=[
	Encodes an ECS entity delta record into `DstBuf` at `WriteOffset` and returns the next offset.

	@param DstBuf buffer -- Destination scratch packet buffer.
	@param WriteOffset number -- Byte offset to write at.
	@param Storage EcsTypes.EcsStorageTable -- Source ECS storage.
	@param ServerEntityId number -- 1-based server entity ID.
	@param Mask number -- Component dirty bitmask (`0x01..0x1F`).
	@return number -- Updated byte write offset.
]=]
function Replication.WriteEntityRecord(
	DstBuf: buffer,
	WriteOffset: number,
	Storage: EcsTypes.EcsStorageTable,
	ServerEntityId: number,
	Mask: number
): number
	return ReplicationCodec.WriteEntityRecord(DstBuf, WriteOffset, Storage, ServerEntityId, Mask)
end

--[=[
	Encodes an entity despawn record into `DstBuf` at `WriteOffset` and returns the next offset.

	@param DstBuf buffer -- Destination scratch packet buffer.
	@param WriteOffset number -- Byte offset to write at.
	@param ServerEntityId number -- 1-based server entity ID.
	@return number -- Updated byte write offset.
]=]
function Replication.WriteDespawnRecord(DstBuf: buffer, WriteOffset: number, ServerEntityId: number): number
	return ReplicationCodec.WriteDespawnRecord(DstBuf, WriteOffset, ServerEntityId)
end

--[=[
	Writes the 8-byte replication packet header and copies active bytes into an exact-sized packet buffer.

	@param ScratchPayload buffer -- Scratch buffer holding encoded records.
	@param TotalBytes number -- Total used byte length including header.
	@param PackedCount number -- Number of records encoded.
	@param ServerEntityCount number -- Current server high-water entity count.
	@param ReplicationTick number -- Monotonic server replication tick.
	@return buffer -- Final trimmed packet buffer.
]=]
function Replication.FinalizePacket(
	ScratchPayload: buffer,
	TotalBytes: number,
	PackedCount: number,
	ServerEntityCount: number,
	ReplicationTick: number
): buffer
	return ReplicationCodec.FinalizePacket(ScratchPayload, TotalBytes, PackedCount, ServerEntityCount, ReplicationTick)
end

--[=[
	Decodes and applies a binary entity delta packet into `State.Storage`.

	@param State ReceiverState -- Receiver mapping state.
	@param Payload buffer -- Incoming binary delta packet.
	@return number -- Number of entity records applied.
]=]
function Replication.ApplyPacket(State: ReceiverState, Payload: buffer): number
	return ReplicationCodec.DecodePacketIntoStorage(State, Payload)
end

-- ============================================================================
-- 2. OBSERVER CULLING CODEC
-- ============================================================================

--[=[
	Writes a 56-byte camera observer frustum snapshot into `PayloadBuffer`.

	@param PayloadBuffer buffer -- Target 56-byte buffer.
	@param CamPos Vector3 -- Camera world position.
	@param Look Vector3 -- Camera look vector.
	@param Up Vector3 -- Camera up vector.
	@param Right Vector3 -- Camera right vector.
	@param ExtraBackPadding number -- Rear culling padding in studs.
	@param CamFov number -- Vertical field of view in degrees.
	@return boolean -- True when packed cleanly.
]=]
function Replication.WriteObserverPayload(
	PayloadBuffer: buffer,
	CamPos: Vector3,
	Look: Vector3,
	Up: Vector3,
	Right: Vector3,
	ExtraBackPadding: number,
	CamFov: number
): boolean
	return ViewObserverCodec.WriteObserverPayload(
		PayloadBuffer,
		CamPos,
		Look,
		Up,
		Right,
		ExtraBackPadding,
		CamFov
	)
end

--[=[
	Unpacks and validates a 56-byte observer payload buffer, orthonormalizing its basis vectors.

	@param PayloadBuffer buffer -- Incoming 56-byte observer packet.
	@return (boolean, ObserverSnapshot?) -- `(IsValid, DecodedSnapshot)`.
]=]
function Replication.UnpackObserver(PayloadBuffer: buffer): (boolean, ObserverSnapshot?)
	return ViewObserverCodec.UnpackAndValidateObserver(PayloadBuffer)
end

--[=[
	Advances the client observer sync throttle and returns a packed payload when ready to send.

	@param DeltaTime number -- Frame delta time in seconds.
	@param PlayerPosition Vector3 -- Current local player world position.
	@return buffer? -- Packed 56-byte observer buffer when due, or `nil`.
]=]
function Replication.StepObserverSync(DeltaTime: number, PlayerPosition: Vector3): buffer?
	return ViewObserverCodec.StepObserverSync(DeltaTime, PlayerPosition)
end

return Replication
