--!strict
--!native
--!optimize 2

--[=[
	@class ReplicationSender
	Client-side throttled sender transmitting 56-byte camera observer frustums
	and 20-byte local player movement transforms over `UnreliableRemoteEvent`s.
]=]

const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const PlayerConfig = require(game:GetService("ReplicatedStorage"):WaitForChild("SharedGameplay"):WaitForChild("Configs"):WaitForChild("PlayerConfig"))
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const ViewObserverCodec = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Render"):WaitForChild("Culling"):WaitForChild("ViewObserverCodec"))
const CameraStore = require(SharedFolder:WaitForChild("SubSystems"):WaitForChild("Camera"):WaitForChild("CameraStore"))
const PlayerService = require(SharedFolder:WaitForChild("SubSystems"):WaitForChild("Player"):WaitForChild("PlayerService"))
const ClientRemotes = require(script.Parent:WaitForChild("ClientRemotes"))

const PLAYER_SYNC_INTERVAL = PlayerConfig.PlayerSyncInterval :: number
const PLAYER_PAYLOAD_BYTES = PlayerConfig.PlayerStatePayloadBytes :: number

const PlayerPayload = buffer.create(PLAYER_PAYLOAD_BYTES) :: buffer
local PlayerSyncAccumulator = PLAYER_SYNC_INTERVAL :: number
local LastPosX, LastPosY, LastPosZ = math.huge, math.huge, math.huge

local ReplicationSender = {}

function ReplicationSender.Step(
	DeltaTime: number,
	PlayerPosition: Vector3,
	Storage: EcsTypes.EcsStorageTable,
	Linker: any
)
	const Remotes = ClientRemotes.Resolve()

	const ObserverPayload = ViewObserverCodec.StepObserverSync(DeltaTime, PlayerPosition)
	if ObserverPayload ~= nil then
		Remotes.ObserverStateRemote:FireServer(ObserverPayload)
	end

	const CamTable = CameraStore.GetCameraTable()
	const Look = CamTable.CameraCFrame.LookVector :: Vector3
	const IsFirstPerson = (CamTable.CameraView == nil or CamTable.CameraView == "FirstPerson") :: boolean

	PlayerService.SyncLocalPlayerEntity(
		not IsFirstPerson,
		PlayerPosition.X,
		PlayerPosition.Y,
		PlayerPosition.Z,
		Look.X,
		Look.Z,
		Storage,
		Linker
	)

	PlayerSyncAccumulator += DeltaTime
	if PlayerSyncAccumulator < PLAYER_SYNC_INTERVAL then
		return
	end
	PlayerSyncAccumulator = 0

	const Dx, Dy, Dz = PlayerPosition.X - LastPosX, PlayerPosition.Y - LastPosY, PlayerPosition.Z - LastPosZ
	if (Dx * Dx + Dy * Dy + Dz * Dz) < 1e-4 then
		return
	end
	LastPosX, LastPosY, LastPosZ = PlayerPosition.X, PlayerPosition.Y, PlayerPosition.Z

	if PlayerService.PackStatePayload(PlayerPayload, PlayerPosition.X, PlayerPosition.Y, PlayerPosition.Z, Look.X, Look.Z) then
		Remotes.PlayerStateRemote:FireServer(PlayerPayload)
	end
end

return ReplicationSender
