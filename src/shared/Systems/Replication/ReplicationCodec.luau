--!strict
--!native
--!optimize 2

--[=[
	@class ReplicationCodec
	Binary entity delta packet encoder/decoder for `VirtualEngine`'s ECS storage.
	Encodes 24-byte `[Right, Up]` basis vectors + 1 handedness bit (`0x20`) in `Mask`
	to reconstruct `[Right, Up, Look]` (`36B`) with zero sign loss across Cubes,
	Wedges, and Cylinders.
]=]

const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const EcsConfigs = require(SharedFolder:WaitForChild("Configs"):WaitForChild("EcsConfigs"))
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const SettingsComponent = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Ecs"))
const ComponentLibrary = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Ecs"):WaitForChild("ComponentLibrary"))

const COMPONENT_STRIDE = EcsConfigs.PositionStride :: number
const DIRECTION_STRIDE = EcsConfigs.DirectionStride :: number
const VISUAL_STRIDE = EcsConfigs.VisualStride :: number
const SETTINGS_STRIDE = EcsConfigs.SettingsStride :: number
const HEADER_BYTES = 8 :: number
const MAX_RECORD_BYTES = 59 :: number

const MASK_POS = 0x01 :: number
const MASK_SIZE = 0x02 :: number
const MASK_BASIS = 0x04 :: number
const MASK_VISUAL = 0x08 :: number
const MASK_SETTINGS = 0x10 :: number
const MASK_BASIS_POSITIVE = 0x20 :: number
const MASK_DESPAWN = 0x80 :: number
const NOT_SHOULD_RENDER = bit32.bnot(SettingsComponent.ShouldRenderMask) :: number

export type ReceiverState = {
	Storage: EcsTypes.EcsStorageTable,
	LocalUserId: number,
	MaxEntities: number,
	ClientSlotByServerId: buffer,
	ServerIdByClientSlot: buffer,
}

local ReplicationCodec = {
	HeaderBytes = HEADER_BYTES,
	MaxRecordBytes = MAX_RECORD_BYTES,
	MaskDespawn = MASK_DESPAWN,
	MaskFullSpawn = 0x1F,
}

function ReplicationCodec.CreateReceiverState(
	Storage: EcsTypes.EcsStorageTable,
	LocalUserId: number
): ReceiverState
	const MaxComp = math.min(buffer.len(Storage.Position), buffer.len(Storage.Size)) // COMPONENT_STRIDE :: number
	const MaxDir = buffer.len(Storage.Direction) // DIRECTION_STRIDE :: number
	const MaxSet = buffer.len(Storage.Settings) // SETTINGS_STRIDE :: number
	const MaxEntities = math.min(MaxComp, MaxDir, MaxSet) :: number
	return {
		Storage = Storage,
		LocalUserId = LocalUserId,
		MaxEntities = MaxEntities,
		ClientSlotByServerId = buffer.create((MaxEntities + 1) * 4),
		ServerIdByClientSlot = buffer.create((MaxEntities + 1) * 4),
	}
end

function ReplicationCodec.WriteDespawnRecord(DstBuf: buffer, WriteOffset: number, ServerEntityId: number): number
	buffer.writeu16(DstBuf, WriteOffset, ServerEntityId)
	buffer.writeu8(DstBuf, WriteOffset + 2, MASK_DESPAWN)
	return WriteOffset + 3
end

function ReplicationCodec.WriteEntityRecord(
	DstBuf: buffer,
	WriteOffset: number,
	Storage: EcsTypes.EcsStorageTable,
	ServerEntityId: number,
	Mask: number
): number
	const ZeroIdx = ServerEntityId - 1 :: number
	const CompOff = ZeroIdx * COMPONENT_STRIDE :: number
	const DirOff = ZeroIdx * DIRECTION_STRIDE :: number

	local EncodedMask = bit32.band(Mask, 0x1F) :: number
	if bit32.band(EncodedMask, MASK_BASIS) ~= 0 then
		const DirBuf = Storage.Direction
		const RX, RY, RZ = buffer.readf32(DirBuf, DirOff), buffer.readf32(DirBuf, DirOff + 4), buffer.readf32(DirBuf, DirOff + 8)
		const UX, UY, UZ = buffer.readf32(DirBuf, DirOff + 12), buffer.readf32(DirBuf, DirOff + 16), buffer.readf32(DirBuf, DirOff + 20)
		const LX, LY, LZ = buffer.readf32(DirBuf, DirOff + 24), buffer.readf32(DirBuf, DirOff + 28), buffer.readf32(DirBuf, DirOff + 32)
		const CrossX, CrossY, CrossZ = RY * UZ - RZ * UY, RZ * UX - RX * UZ, RX * UY - RY * UX
		if (CrossX * LX + CrossY * LY + CrossZ * LZ) >= 0 then
			EncodedMask = bit32.bor(EncodedMask, MASK_BASIS_POSITIVE)
		end
	end

	buffer.writeu16(DstBuf, WriteOffset, ServerEntityId)
	buffer.writeu8(DstBuf, WriteOffset + 2, EncodedMask)
	local Cursor = WriteOffset + 3 :: number

	if bit32.band(EncodedMask, MASK_POS) ~= 0 then
		buffer.copy(DstBuf, Cursor, Storage.Position, CompOff, COMPONENT_STRIDE)
		Cursor += COMPONENT_STRIDE
	end
	if bit32.band(EncodedMask, MASK_SIZE) ~= 0 then
		buffer.copy(DstBuf, Cursor, Storage.Size, CompOff, COMPONENT_STRIDE)
		Cursor += COMPONENT_STRIDE
	end
	if bit32.band(EncodedMask, MASK_BASIS) ~= 0 then
		buffer.copy(DstBuf, Cursor, Storage.Direction, DirOff, 24)
		Cursor += 24
	end
	if bit32.band(EncodedMask, MASK_VISUAL) ~= 0 then
		buffer.copy(DstBuf, Cursor, Storage.Visual, ZeroIdx * VISUAL_STRIDE, VISUAL_STRIDE)
		Cursor += VISUAL_STRIDE
	end
	if bit32.band(EncodedMask, MASK_SETTINGS) ~= 0 then
		buffer.copy(DstBuf, Cursor, Storage.Settings, ZeroIdx * SETTINGS_STRIDE, SETTINGS_STRIDE)
		Cursor += SETTINGS_STRIDE
	end
	return Cursor
end

function ReplicationCodec.FinalizePacket(
	ScratchPayload: buffer,
	TotalBytes: number,
	PackedCount: number,
	ServerEntityCount: number,
	ReplicationTick: number
): buffer
	buffer.writeu16(ScratchPayload, 0, PackedCount)
	buffer.writeu16(ScratchPayload, 2, ServerEntityCount)
	buffer.writeu32(ScratchPayload, 4, ReplicationTick)
	const Packet = buffer.create(TotalBytes)
	buffer.copy(Packet, 0, ScratchPayload, 0, TotalBytes)
	return Packet
end

local function recordBodySize(Mask: number): number
	return (if bit32.band(Mask, MASK_POS) ~= 0 then 12 else 0)
		+ (if bit32.band(Mask, MASK_SIZE) ~= 0 then 12 else 0)
		+ (if bit32.band(Mask, MASK_BASIS) ~= 0 then 24 else 0)
		+ (if bit32.band(Mask, MASK_VISUAL) ~= 0 then 4 else 0)
		+ (if bit32.band(Mask, MASK_SETTINGS) ~= 0 then 4 else 0)
end

function ReplicationCodec.DecodePacketIntoStorage(State: ReceiverState, Payload: buffer): number
	if typeof(Payload) ~= "buffer" then
		return 0
	end
	const PayloadLen = buffer.len(Payload) :: number
	if PayloadLen < HEADER_BYTES then
		return 0
	end

	const UpdatedCount = buffer.readu16(Payload, 0) :: number
	if UpdatedCount * 3 + HEADER_BYTES > PayloadLen then
		return 0
	end

	const Storage = State.Storage
	const LocalPos, LocalSize, LocalDir = Storage.Position, Storage.Size, Storage.Direction
	const LocalVis, LocalSet = Storage.Visual, Storage.Settings
	const MaxEntities = State.MaxEntities :: number
	const LocalUserId = State.LocalUserId :: number
	const ClientSlotByServerId = State.ClientSlotByServerId :: buffer
	const ServerIdByClientSlot = State.ServerIdByClientSlot :: buffer
	const BoundLinker = Storage.OopLinker

	local ReadOffset = HEADER_BYTES :: number
	local AppliedCount = 0 :: number

	for _ = 1, UpdatedCount do
		if ReadOffset + 3 > PayloadLen then
			break
		end
		const ServerId = buffer.readu16(Payload, ReadOffset) :: number
		const Mask = buffer.readu8(Payload, ReadOffset + 2) :: number
		ReadOffset += 3

		if Mask == MASK_DESPAWN then
			if ServerId > 0 and ServerId <= MaxEntities then
				const FreedSlot = buffer.readu32(ClientSlotByServerId, ServerId * 4) :: number
				if FreedSlot > 0 then
					buffer.writeu32(ClientSlotByServerId, ServerId * 4, 0)
					buffer.writeu32(ServerIdByClientSlot, FreedSlot * 4, 0)
					ComponentLibrary.SetOopId(0, FreedSlot, Storage)
					SettingsComponent.FreeEntity(FreedSlot, Storage)
					AppliedCount += 1
				end
			end
			continue
		end

		const NeededBytes = recordBodySize(Mask) :: number
		if ReadOffset + NeededBytes > PayloadLen then
			break
		end
		if ServerId <= 0 or ServerId > MaxEntities then
			ReadOffset += NeededBytes
			continue
		end

		local TargetSlot = buffer.readu32(ClientSlotByServerId, ServerId * 4) :: number
		if TargetSlot == 0 then
			TargetSlot = SettingsComponent.AllocateEntity(Storage)
			if TargetSlot <= 0 then
				break
			end
			buffer.writeu32(ClientSlotByServerId, ServerId * 4, TargetSlot)
			buffer.writeu32(ServerIdByClientSlot, TargetSlot * 4, ServerId)
		end

		const ZeroIdx = TargetSlot - 1 :: number
		const CompOff = ZeroIdx * COMPONENT_STRIDE :: number
		const DirOff = ZeroIdx * DIRECTION_STRIDE :: number

		if bit32.band(Mask, MASK_POS) ~= 0 then
			buffer.copy(LocalPos, CompOff, Payload, ReadOffset, COMPONENT_STRIDE)
			ReadOffset += COMPONENT_STRIDE
		end
		if bit32.band(Mask, MASK_SIZE) ~= 0 then
			buffer.copy(LocalSize, CompOff, Payload, ReadOffset, COMPONENT_STRIDE)
			ReadOffset += COMPONENT_STRIDE
		end
		if bit32.band(Mask, MASK_BASIS) ~= 0 then
			const RX, RY, RZ = buffer.readf32(Payload, ReadOffset), buffer.readf32(Payload, ReadOffset + 4), buffer.readf32(Payload, ReadOffset + 8)
			const UX, UY, UZ = buffer.readf32(Payload, ReadOffset + 12), buffer.readf32(Payload, ReadOffset + 16), buffer.readf32(Payload, ReadOffset + 20)
			ReadOffset += 24
			const Sign = if bit32.band(Mask, MASK_BASIS_POSITIVE) ~= 0 then 1 else -1 :: number
			const LX = (RY * UZ - RZ * UY) * Sign :: number
			const LY = (RZ * UX - RX * UZ) * Sign :: number
			const LZ = (RX * UY - RY * UX) * Sign :: number
			buffer.writef32(LocalDir, DirOff, RX)
			buffer.writef32(LocalDir, DirOff + 4, RY)
			buffer.writef32(LocalDir, DirOff + 8, RZ)
			buffer.writef32(LocalDir, DirOff + 12, UX)
			buffer.writef32(LocalDir, DirOff + 16, UY)
			buffer.writef32(LocalDir, DirOff + 20, UZ)
			buffer.writef32(LocalDir, DirOff + 24, LX)
			buffer.writef32(LocalDir, DirOff + 28, LY)
			buffer.writef32(LocalDir, DirOff + 32, LZ)
		end
		if bit32.band(Mask, MASK_VISUAL) ~= 0 then
			buffer.copy(LocalVis, ZeroIdx * VISUAL_STRIDE, Payload, ReadOffset, VISUAL_STRIDE)
			ReadOffset += VISUAL_STRIDE
		end
		if bit32.band(Mask, MASK_SETTINGS) ~= 0 then
			const SetOff = ZeroIdx * SETTINGS_STRIDE :: number
			buffer.copy(LocalSet, SetOff, Payload, ReadOffset, SETTINGS_STRIDE)
			ReadOffset += SETTINGS_STRIDE

			const ReplicatedSet = buffer.readu32(LocalSet, SetOff) :: number
			const ReplicatedOopId = ComponentLibrary.GetOopId(TargetSlot, Storage) :: number
			if ReplicatedOopId > 0 and BoundLinker ~= nil then
				const LinkedObj = BoundLinker.OopList[ReplicatedOopId]
				if type(LinkedObj) == "table" then
					BoundLinker:SetOopObjectAtId(ReplicatedOopId, LinkedObj, TargetSlot, Storage)
					if LocalUserId ~= 0 and LinkedObj.UserId == LocalUserId then
						buffer.writeu32(LocalSet, SetOff, bit32.band(ReplicatedSet, NOT_SHOULD_RENDER))
					end
				end
			end
		end

		SettingsComponent.MarkDirty(TargetSlot, Storage)
		AppliedCount += 1
	end

	return AppliedCount
end

return ReplicationCodec
