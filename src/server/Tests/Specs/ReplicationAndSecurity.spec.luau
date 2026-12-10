--!strict
--!native
--!optimize 2

--[=[
	@class ReplicationAndSecuritySpec
	TestEZ specification for binary delta `ReplicationCodec`, `ViewObserverCodec`,
	`PlayerService` ECS/OopLinker sync, and `InputValidator` envelope hardening.
]=]

const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage
const ServerScriptService = game:GetService("ServerScriptService") :: ServerScriptService

const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const SystemsFolder = SharedFolder:WaitForChild("Systems")
const SubSystemsFolder = SharedFolder:WaitForChild("SubSystems")
const ServerFolder = ServerScriptService:WaitForChild("Server")

const SettingsComponent = require(SystemsFolder:WaitForChild("Ecs"))
const ComponentLibrary = require(SystemsFolder:WaitForChild("Ecs"):WaitForChild("ComponentLibrary"))
const OopLinker = require(SubSystemsFolder:WaitForChild("OopLinker"))
const ReplicationCodec = require(SystemsFolder:WaitForChild("Replication"):WaitForChild("ReplicationCodec"))
const ViewObserverCodec = require(SystemsFolder:WaitForChild("Render"):WaitForChild("Culling"):WaitForChild("ViewObserverCodec"))
const PlayerService = require(SubSystemsFolder:WaitForChild("Player"):WaitForChild("PlayerService"))
const InputValidator = require(ServerFolder:WaitForChild("InputValidator"))
const Replicator = require(ServerFolder:WaitForChild("Replication"))

return function()
	describe("ReplicationCodec binary delta encoding & handedness", function()
		it("replicates spawn, basis handedness (Cube & Cylinder), partial deltas, and despawn", function()
			const ServerStorage = SettingsComponent.CreateStorage(16)
			const ClientStorage = SettingsComponent.CreateStorage(16)

			const CubeId = SettingsComponent.AllocateEntity(ServerStorage)
			ComponentLibrary.AddSettingsComponent(CubeId, ServerStorage)
			ComponentLibrary.SetTextureId(3, CubeId, ServerStorage)
			ComponentLibrary.AddPositionComponent(Vector3.new(10, 5, -20), CubeId, ServerStorage)
			ComponentLibrary.AddSizeComponent(Vector3.new(4, 6, 8), CubeId, ServerStorage)
			ComponentLibrary.AddDirectionComponent(
				Vector3.new(1, 0, 0),
				Vector3.new(0, 1, 0),
				Vector3.new(0, 0, -1),
				CubeId,
				ServerStorage
			)
			ComponentLibrary.AddVisualComponent(200, 100, 50, CubeId, ServerStorage)

			const CylId = SettingsComponent.AllocateEntity(ServerStorage)
			ComponentLibrary.AddSettingsComponent(CylId, ServerStorage)
			ComponentLibrary.AddPositionComponent(Vector3.new(-8, 3, -15), CylId, ServerStorage)
			ComponentLibrary.AddSizeComponent(Vector3.new(5, 2, 2), CylId, ServerStorage)
			ComponentLibrary.AddDirectionComponent(
				Vector3.new(0, 1, 0),
				Vector3.new(1, 0, 0),
				Vector3.new(0, 0, 1),
				CylId,
				ServerStorage
			)
			ComponentLibrary.AddVisualComponent(80, 180, 240, CylId, ServerStorage)

			const Scratch = buffer.create(1024)
			local Cursor = ReplicationCodec.HeaderBytes
			Cursor = ReplicationCodec.WriteEntityRecord(Scratch, Cursor, ServerStorage, CubeId, 0x1F)
			Cursor = ReplicationCodec.WriteEntityRecord(Scratch, Cursor, ServerStorage, CylId, 0x1F)
			const Packet1 = ReplicationCodec.FinalizePacket(Scratch, Cursor, 2, 2, 1)

			const Receiver = ReplicationCodec.CreateReceiverState(ClientStorage, 0)
			const Applied1 = ReplicationCodec.DecodePacketIntoStorage(Receiver, Packet1)
			expect(Applied1).to.equal(2)

			const ClientCubeSlot = buffer.readu32(Receiver.ClientSlotByServerId, CubeId * 4)
			const ClientCylSlot = buffer.readu32(Receiver.ClientSlotByServerId, CylId * 4)
			expect(ClientCubeSlot > 0).to.equal(true)
			expect(ClientCylSlot > 0).to.equal(true)
			expect(ComponentLibrary.GetTextureId(ClientCubeSlot, ClientStorage)).to.equal(3)

			const CR, CU, CL = ComponentLibrary.ReadDirectionComponent(ClientCubeSlot, ClientStorage)
			expect((CR - Vector3.new(1, 0, 0)).Magnitude < 1e-4).to.equal(true)
			expect((CU - Vector3.new(0, 1, 0)).Magnitude < 1e-4).to.equal(true)
			expect((CL - Vector3.new(0, 0, -1)).Magnitude < 1e-4).to.equal(true)

			const YR, YU, YL = ComponentLibrary.ReadDirectionComponent(ClientCylSlot, ClientStorage)
			expect((YR - Vector3.new(0, 1, 0)).Magnitude < 1e-4).to.equal(true)
			expect((YU - Vector3.new(1, 0, 0)).Magnitude < 1e-4).to.equal(true)
			expect((YL - Vector3.new(0, 0, 1)).Magnitude < 1e-4).to.equal(true)

			ComponentLibrary.AddPositionComponent(Vector3.new(25, 9, -30), CubeId, ServerStorage)
			Cursor = ReplicationCodec.HeaderBytes
			Cursor = ReplicationCodec.WriteEntityRecord(Scratch, Cursor, ServerStorage, CubeId, 0x01)
			Cursor = ReplicationCodec.WriteDespawnRecord(Scratch, Cursor, CylId)
			const Packet2 = ReplicationCodec.FinalizePacket(Scratch, Cursor, 2, 2, 2)

			const Applied2 = ReplicationCodec.DecodePacketIntoStorage(Receiver, Packet2)
			expect(Applied2).to.equal(2)
			expect((ComponentLibrary.ReadPositionComponent(ClientCubeSlot, ClientStorage) - Vector3.new(25, 9, -30)).Magnitude < 1e-4).to.equal(true)
			expect(ComponentLibrary.IsAlive(ClientCylSlot, ClientStorage)).to.equal(false)
			expect(buffer.readu32(Receiver.ClientSlotByServerId, CylId * 4)).to.equal(0)
		end)

		it("ignores truncated or malformed replication buffers safely", function()
			const ClientStorage = SettingsComponent.CreateStorage(8)
			const Receiver = ReplicationCodec.CreateReceiverState(ClientStorage, 0)
			const Truncated = buffer.create(4)
			expect(ReplicationCodec.DecodePacketIntoStorage(Receiver, Truncated)).to.equal(0)

			const ClaimedHuge = buffer.create(10)
			buffer.writeu16(ClaimedHuge, 0, 50)
			expect(ReplicationCodec.DecodePacketIntoStorage(Receiver, ClaimedHuge)).to.equal(0)
		end)
	end)

	describe("ViewObserverCodec validation", function()
		it("packs valid 56-byte camera observer payloads and rejects NaN or non-orthonormal axes", function()
			const Buf = buffer.create(ViewObserverCodec.ObserverPayloadBytes)
			const Packed = ViewObserverCodec.WriteObserverPayload(
				Buf,
				Vector3.new(5, 12, -20),
				Vector3.new(0, 0, -1),
				Vector3.new(0, 1, 0),
				Vector3.new(1, 0, 0),
				6,
				75
			)
			expect(Packed).to.equal(true)

			const Valid, Decoded = ViewObserverCodec.UnpackAndValidateObserver(Buf)
			expect(Valid).to.equal(true)
			expect(Decoded ~= nil).to.equal(true)
			if Decoded then
				expect(math.abs(Decoded.OriginX - 5) < 1e-4).to.equal(true)
				expect(math.abs(Decoded.FovDegrees - 75) < 1e-4).to.equal(true)
			end

			buffer.writef32(Buf, 0, 0 / 0)
			const NaNValid = ViewObserverCodec.UnpackAndValidateObserver(Buf)
			expect(NaNValid).to.equal(false)

			ViewObserverCodec.WriteObserverPayload(
				Buf,
				Vector3.zero,
				Vector3.new(0, 1, 0),
				Vector3.new(0, 1, 0),
				Vector3.new(1, 0, 0),
				0,
				70
			)
			const CollinearValid = ViewObserverCodec.UnpackAndValidateObserver(Buf)
			expect(CollinearValid).to.equal(false)
		end)
	end)

	describe("PlayerService & InputValidator security", function()
		it("spawns player entities, validates 20-byte state payloads, and links OopIds", function()
			const Storage = SettingsComponent.CreateStorage(16)
			const Linker = OopLinker.new(Storage, true)
			const MockPlayer: any = { UserId = 12345, Name = "TestHero" }

			const Record = PlayerService.RegisterPlayer(MockPlayer, Storage, Linker)
			expect(Record ~= nil).to.equal(true)
			if not Record then
				return
			end
			expect(Record.EntityId > 0).to.equal(true)
			expect(Record.OopId > 0).to.equal(true)
			expect(Linker:GetOopObjectFromEcs(Record.EntityId, Storage)).to.equal(Record)

			const StateBuf = buffer.create(20)
			expect(PlayerService.PackStatePayload(StateBuf, 14, 8, -22, 0, -1)).to.equal(true)
			expect(PlayerService.ApplyStatePayload(MockPlayer, StateBuf, Storage)).to.equal(true)
			expect((Record:GetPosition() - Vector3.new(14, 8, -22)).Magnitude < 1e-4).to.equal(true)

			buffer.writef32(StateBuf, 4, math.huge)
			expect(PlayerService.ApplyStatePayload(MockPlayer, StateBuf, Storage)).to.equal(false)

			const SpawnedEntityId = Record.EntityId
			PlayerService.RemovePlayer(MockPlayer, Storage, Linker)
			expect(Record.EntityId).to.equal(0)
			expect(ComponentLibrary.IsAlive(SpawnedEntityId, Storage)).to.equal(false)
			expect(ComponentLibrary.IsAlive(0, Storage)).to.equal(false)
		end)

		it("rejects NaN, non-unit directions, and malformed buffer lengths in InputValidator", function()
			expect(InputValidator.IsFiniteNumber(42, 100)).to.equal(true)
			expect(InputValidator.IsFiniteNumber(0 / 0, 100)).to.equal(false)
			expect(InputValidator.IsFiniteNumber(500, 100)).to.equal(false)
			expect(InputValidator.GetValidDirection(Vector3.new(0, 0, -1)) ~= nil).to.equal(true)
			expect(InputValidator.GetValidDirection(Vector3.new(0 / 0, 0, -1))).to.equal(nil)
			expect(InputValidator.GetValidDirection(Vector3.new(5, 0, 0))).to.equal(nil)
			expect(InputValidator.IsValidBufferSize(buffer.create(20), 20)).to.equal(true)
			expect(InputValidator.IsValidBufferSize(buffer.create(12), 20)).to.equal(false)
		end)

		it("binds pre-created ReplicatedStorage.CoreEvents remotes and exposes Start as Replicator's only function", function()
			const CoreEvents = ReplicatedStorage:FindFirstChild("CoreEvents")
			expect(CoreEvents ~= nil).to.equal(true)
			if CoreEvents then
				expect(CoreEvents:FindFirstChild("ReplicateEntitiesEvent") ~= nil).to.equal(true)
				expect(CoreEvents:FindFirstChild("ObserverStateEvent") ~= nil).to.equal(true)
				expect(CoreEvents:FindFirstChild("TextureSyncEvent") ~= nil).to.equal(true)
				expect(CoreEvents:FindFirstChild("PlayerStateEvent") ~= nil).to.equal(true)
				expect(CoreEvents:FindFirstChild("PlayerRegistryEvent") ~= nil).to.equal(true)
			end

			local ExportCount = 0 :: number
			for Key, Value in pairs(Replicator :: { [string]: any }) do
				ExportCount += 1
				expect(Key).to.equal("Start")
				expect(type(Value)).to.equal("function")
			end
			expect(ExportCount).to.equal(1)
		end)
	end)
end
