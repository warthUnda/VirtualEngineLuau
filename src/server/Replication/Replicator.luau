--!strict
--!native
--!optimize 2

--[=[
	@class Replicator
	Server replication orchestrator creating `CoreEvents` remotes, validating
	incoming `ObserverState` and `PlayerState` packets via `InputValidator`,
	managing `PlayerService` records, and streaming per-viewer ECS deltas.
]=]

const Players = game:GetService("Players") :: Players
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage
const RunService = game:GetService("RunService") :: RunService

const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const PlayerConfig = require(game:GetService("ReplicatedStorage"):WaitForChild("SharedGameplay"):WaitForChild("Configs"):WaitForChild("PlayerConfig"))
const TextureTable = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Render"):WaitForChild("Texture"):WaitForChild("TextureTable"))
const ViewObserverCodec = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Render"):WaitForChild("Culling"):WaitForChild("ViewObserverCodec"))
const PlayerService = require(SharedFolder:WaitForChild("SubSystems"):WaitForChild("Player"):WaitForChild("PlayerService"))
const InputValidator = require(script.Parent.Parent:WaitForChild("InputValidator"))
const ServerEcsStorage = require(script.Parent:WaitForChild("ServerEcsStorage"))
const EntityVersionTracker = require(script.Parent:WaitForChild("EntityVersionTracker"))
const PlayerCuller = require(script.Parent:WaitForChild("PlayerCuller"))

const OBSERVER_BYTES = ViewObserverCodec.ObserverPayloadBytes :: number
const PLAYER_STATE_BYTES = PlayerConfig.PlayerStatePayloadBytes :: number
const REPLICATION_INTERVAL = 0.05 :: number

local Started = false :: boolean
local StepAccumulator = 0 :: number

local Replicator = {}

local function ensureFolder(Parent: Instance, Name: string): Folder
	const Existing = Parent:FindFirstChild(Name)
	if Existing and Existing:IsA("Folder") then
		return Existing
	end
	const Created = Instance.new("Folder")
	Created.Name = Name
	Created.Parent = Parent
	return Created
end

local function ensureRemoteEvent(Parent: Folder, Name: string): RemoteEvent
	const Existing = Parent:FindFirstChild(Name)
	if Existing and Existing:IsA("RemoteEvent") then
		return Existing
	end
	const Created = Instance.new("RemoteEvent")
	Created.Name = Name
	Created.Parent = Parent
	return Created
end

local function ensureUnreliableRemote(Parent: Folder, Name: string): UnreliableRemoteEvent
	const Existing = Parent:FindFirstChild(Name)
	if Existing and Existing:IsA("UnreliableRemoteEvent") then
		return Existing
	end
	const Created = Instance.new("UnreliableRemoteEvent")
	Created.Name = Name
	Created.Parent = Parent
	return Created
end

function Replicator.EnsureRemotes()
	const EventsFolder = ensureFolder(ReplicatedStorage, PlayerConfig.CoreEventsFolderName)
	return {
		ReplicateRemote = ensureRemoteEvent(EventsFolder, PlayerConfig.ReplicateRemoteEventName),
		TextureSyncRemote = ensureRemoteEvent(EventsFolder, PlayerConfig.TextureSyncRemoteEventName),
		PlayerRegistryRemote = ensureRemoteEvent(EventsFolder, PlayerConfig.PlayerRegistryRemoteEventName),
		ObserverStateRemote = ensureUnreliableRemote(EventsFolder, PlayerConfig.ObserverRemoteEventName),
		PlayerStateRemote = ensureUnreliableRemote(EventsFolder, PlayerConfig.PlayerStateRemoteEventName),
	}
end

function Replicator.Start()
	if Started then
		return
	end
	Started = true

	const Remotes = Replicator.EnsureRemotes()
	const Storage = ServerEcsStorage.Storage
	const Linker = ServerEcsStorage.OopLinker
	const InitialCount = ServerEcsStorage.PopulateFromWorkspace()
	print("[Replicator] Server ECS populated from Workspace:", InitialCount)

	workspace.DescendantAdded:Connect(function(Descendant: Instance)
		ServerEcsStorage.RegisterPart(Descendant)
	end)

	PlayerService.SetRegistryChangedCallback(function(Entries)
		Remotes.PlayerRegistryRemote:FireAllClients(Entries)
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

	Remotes.ReplicateRemote.OnServerEvent:Connect(function(PlayerObject: Player)
		if not InputValidator.CheckRate(PlayerObject, "ReadySync") then
			return
		end
		PlayerCuller.MarkClientReady(PlayerObject, ServerEcsStorage.GetEntityCount())
	end)

	Remotes.TextureSyncRemote.OnServerEvent:Connect(function(PlayerObject: Player)
		if not InputValidator.CheckRate(PlayerObject, "TextureSync") then
			return
		end
		Remotes.TextureSyncRemote:FireClient(PlayerObject, TextureTable.ExportEntries())
	end)

	Remotes.PlayerRegistryRemote.OnServerEvent:Connect(function(PlayerObject: Player)
		if not InputValidator.CheckRate(PlayerObject, "PlayerRegistry") then
			return
		end
		Remotes.PlayerRegistryRemote:FireClient(PlayerObject, PlayerService.ExportRegistryEntries())
	end)

	Remotes.ObserverStateRemote.OnServerEvent:Connect(function(PlayerObject: Player, Payload: any)
		if not InputValidator.ValidateBufferEnvelope(PlayerObject, "ObserverState", Payload, OBSERVER_BYTES) then
			return
		end
		if not PlayerCuller.UpdateObserver(PlayerObject, Payload :: buffer, ServerEcsStorage.GetEntityCount()) then
			InputValidator.Strike(PlayerObject, "malformed observer vectors")
		end
	end)

	Remotes.PlayerStateRemote.OnServerEvent:Connect(function(PlayerObject: Player, Payload: any)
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
		ServerEcsStorage.StepMovingParts()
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
				Remotes.ReplicateRemote:FireClient(PlayerObject, Packet)
			end
		end
	end)
end

return Replicator
