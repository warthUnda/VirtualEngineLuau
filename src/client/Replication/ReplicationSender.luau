--!strict
--!native
--!optimize 2

--[=[
	@class ReplicationSender
	Client outbound state transmitter firing throttled 56-byte camera observer
	packets and 20-byte player transform packets to the server.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const ClientFolder = script.Parent.Parent
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")

-- Libraries --
const PlayerConfig =
	require(ReplicatedStorage:WaitForChild("SharedGameplay"):WaitForChild("Configs"):WaitForChild("PlayerConfig"))
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const CameraStore = require(ClientFolder:WaitForChild("SubSystems"):WaitForChild("Camera"):WaitForChild("CameraStore"))
const PlayerService =
	require(SharedFolder:WaitForChild("SubSystems"):WaitForChild("Player"):WaitForChild("PlayerService"))
const ClientRemotes = require(script.Parent:WaitForChild("ClientRemotes"))
const ClientObserverSync = require(script.Parent:WaitForChild("ClientObserverSync"))
const PlayerClientSync = require(script.Parent:WaitForChild("PlayerClientSync"))

-- Configs --
const PLAYER_SYNC_INTERVAL = PlayerConfig.PlayerSyncInterval :: number
const PLAYER_PAYLOAD_BYTES = PlayerConfig.PlayerStatePayloadBytes :: number

-- Variables --
local PlayerSyncAccumulator = PLAYER_SYNC_INTERVAL :: number
local LastPosX = math.huge :: number
local LastPosY = math.huge :: number
local LastPosZ = math.huge :: number

-- Buffers
const PlayerPayload = buffer.create(PLAYER_PAYLOAD_BYTES) :: buffer

-- Tables --
local ReplicationSender = {}

-- Functions --

--[=[
	Steps client observer sync, local player ECS entity visibility/pose sync,
	and throttled outbound `PlayerStateEvent` updates.

	@param DeltaTime number -- Frame delta time in seconds.
	@param PlayerPosition Vector3 -- Current local player world position.
	@param Storage EcsTypes.EcsStorageTable -- Client ECS storage.
	@param Linker any -- Client `OopLinker` instance.
]=]
function ReplicationSender.Step(
	DeltaTime: number,
	PlayerPosition: Vector3,
	Storage: EcsTypes.EcsStorageTable,
	Linker: any
)
	const Remotes = ClientRemotes.Resolve()

	const ObserverPayload = ClientObserverSync.StepObserverSync(DeltaTime, PlayerPosition)
	if ObserverPayload ~= nil then
		Remotes.ObserverStateRemote:FireServer(ObserverPayload)
	end

	const CamTable = CameraStore.GetCameraTable()
	const Look = CamTable.CameraCFrame.LookVector :: Vector3
	const IsFirstPerson = (CamTable.CameraView == nil or CamTable.CameraView == "FirstPerson") :: boolean

	PlayerClientSync.SyncLocalPlayerEntity(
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

	const Dx: number, Dy: number, Dz: number =
		PlayerPosition.X - LastPosX, PlayerPosition.Y - LastPosY, PlayerPosition.Z - LastPosZ
	if (Dx * Dx + Dy * Dy + Dz * Dz) < 1e-4 then
		return
	end
	LastPosX, LastPosY, LastPosZ = PlayerPosition.X, PlayerPosition.Y, PlayerPosition.Z

	if PlayerService.PackStatePayload(PlayerPayload, PlayerPosition.X, PlayerPosition.Y, PlayerPosition.Z, Look.X, Look.Z) then
		Remotes.PlayerStateRemote:FireServer(PlayerPayload)
	end
end

return ReplicationSender
