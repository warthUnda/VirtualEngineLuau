--!strict
--!native
--!optimize 2

--[=[
	@class Replicator
	Server replication orchestrator binding pre-created `CoreEvents` remotes,
	validating incoming `ObserverState` and `PlayerState` packets via `InputValidator`,
	managing `PlayerService` records, and streaming per-viewer ECS deltas.
]=]

-- Services --
const Players = game:GetService("Players") :: Players
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage
const RunService = game:GetService("RunService") :: RunService

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const SharedGameplayFolder = ReplicatedStorage:WaitForChild("SharedGameplay")

-- Libraries --
const PlayerConfig = require(SharedGameplayFolder:WaitForChild("Configs"):WaitForChild("PlayerConfig"))
const TextureTable =
	require(SharedFolder:WaitForChild("Systems"):WaitForChild("Render"):WaitForChild("Texture"):WaitForChild("TextureTable"))
const ViewObserverCodec =
	require(SharedFolder:WaitForChild("Systems"):WaitForChild("Render"):WaitForChild("Culling"):WaitForChild("ViewObserverCodec"))
const PlayerService = require(SharedFolder:WaitForChild("SubSystems"):WaitForChild("Player"):WaitForChild("PlayerService"))
const InputValidator = require(script.Parent:WaitForChild("InputValidator"))
const ServerEcsStorage = require(script:WaitForChild("ServerEcsStorage"))
const EntityVersionTracker = require(script:WaitForChild("EntityVersionTracker"))
const PlayerCuller = require(script:WaitForChild("PlayerCuller"))

-- Configs --
const OBSERVER_BYTES = ViewObserverCodec.ObserverPayloadBytes :: number
const PLAYER_STATE_BYTES = PlayerConfig.PlayerStatePayloadBytes :: number
const REPLICATION_INTERVAL = 0.05 :: number

-- Remote Events --
const EventsFolder = ReplicatedStorage:WaitForChild(PlayerConfig.CoreEventsFolderName)
const ReplicateRemote = EventsFolder:WaitForChild(PlayerConfig.ReplicateRemoteEventName) :: RemoteEvent
const TextureSyncRemote = EventsFolder:WaitForChild(PlayerConfig.TextureSyncRemoteEventName) :: RemoteEvent
const PlayerRegistryRemote = EventsFolder:WaitForChild(PlayerConfig.PlayerRegistryRemoteEventName) :: RemoteEvent
const ObserverStateRemote = EventsFolder:WaitForChild(PlayerConfig.ObserverRemoteEventName) :: UnreliableRemoteEvent
const PlayerStateRemote = EventsFolder:WaitForChild(PlayerConfig.PlayerStateRemoteEventName) :: UnreliableRemoteEvent

-- Variables --
local Started = false :: boolean
local StepAccumulator = 0 :: number

-- Tables --
local Replicator = {}

-- Functions --
-- ============================================================================
-- 1. SERVER REPLICATION ORCHESTRATION
-- ============================================================================

--[=[
	Starts server-authoritative ECS workspace ingestion, player lifecycle hooks,
	remote listeners, and per-viewer replication streaming.
]=]
function Replicator.Start()
	if Started then
		return
	end
	Started = true

	const Storage = ServerEcsStorage.Storage
	const Linker = ServerEcsStorage.OopLinker
	const InitialCount = ServerEcsStorage.PopulateFromWorkspace()
	print("[Replicator] Server ECS populated from Workspace:", InitialCount)

	PlayerService.SetRegistryChangedCallback(function(Entries)
		PlayerRegistryRemote:FireAllClients(Entries)
	end)

	for _, ExistingPlayer: Player in ipairs(Players:GetPlayers()) do
		PlayerService.RegisterPlayer(ExistingPlayer, Storage, Linker)
	end
	Players.PlayerAdded:Connect(function(JoiningPlayer: Player)
		PlayerService.RegisterPlayer(JoiningPlayer, Storage, Linker)
	end)
	Players.PlayerRemoving:Connect(function(LeavingPlayer: Player)
		PlayerCuller.RemovePlayerState(LeavingPlayer)
		PlayerService.RemovePlayer(LeavingPlayer, Storage, Linker)
	end)

	ReplicateRemote.OnServerEvent:Connect(function(PlayerObject: Player)
		if not InputValidator.CheckRate(PlayerObject, "ReadySync") then
			return
		end
		PlayerCuller.MarkClientReady(PlayerObject, ServerEcsStorage.GetEntityCount())
	end)

	TextureSyncRemote.OnServerEvent:Connect(function(PlayerObject: Player)
		if not InputValidator.CheckRate(PlayerObject, "TextureSync") then
			return
		end
		TextureSyncRemote:FireClient(PlayerObject, TextureTable.ExportEntries())
	end)

	PlayerRegistryRemote.OnServerEvent:Connect(function(PlayerObject: Player)
		if not InputValidator.CheckRate(PlayerObject, "PlayerRegistry") then
			return
		end
		PlayerRegistryRemote:FireClient(PlayerObject, PlayerService.ExportRegistryEntries())
	end)

	ObserverStateRemote.OnServerEvent:Connect(function(PlayerObject: Player, Payload: any)
		if not InputValidator.ValidateBufferEnvelope(PlayerObject, "ObserverState", Payload, OBSERVER_BYTES) then
			return
		end
		if not PlayerCuller.UpdateObserver(PlayerObject, Payload :: buffer, ServerEcsStorage.GetEntityCount()) then
			InputValidator.Strike(PlayerObject, "malformed observer vectors")
		end
	end)

	PlayerStateRemote.OnServerEvent:Connect(function(PlayerObject: Player, Payload: any)
		if not InputValidator.ValidateBufferEnvelope(PlayerObject, "PlayerState", Payload, PLAYER_STATE_BYTES) then
			return
		end
		const Record = PlayerService.GetPlayerRecord(PlayerObject)
		if not Record or not InputValidator.ValidateEntityOwnership(PlayerObject, Record.Player, "player record mismatch") then
			return
		end
		if not PlayerService.ApplyStatePayload(PlayerObject, Payload :: buffer, Storage) then
			InputValidator.Strike(PlayerObject, "malformed player state floats")
		end
	end)

	RunService.Heartbeat:Connect(function(Dt: number)
		StepAccumulator += Dt
		if StepAccumulator < REPLICATION_INTERVAL then
			return
		end
		StepAccumulator = 0

		const EntityCount = ServerEcsStorage.GetEntityCount()
		EntityVersionTracker.SyncEntityVersions(EntityCount)
		for _, PlayerObject: Player in ipairs(Players:GetPlayers()) do
			if not PlayerCuller.IsClientReady(PlayerObject) then
				continue
			end
			const Packet = PlayerCuller.CullObjects(PlayerObject, true)
			if Packet ~= nil then
				ReplicateRemote:FireClient(PlayerObject, Packet)
			end
		end
	end)
end

return Replicator
