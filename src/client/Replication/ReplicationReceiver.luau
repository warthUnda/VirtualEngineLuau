--!strict
--!native
--!optimize 2

--[=[
	@class ReplicationReceiver
	Client replication listener applying incoming `ReplicationCodec` binary packets,
	`TextureTable` entries, and `PlayerClientSync` registry updates into `EcsStorage`.
]=]

-- Services --
const Players = game:GetService("Players") :: Players
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")

-- Libraries --
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const ReplicationCodec =
	require(SharedFolder:WaitForChild("Systems"):WaitForChild("Replication"):WaitForChild("ReplicationCodec"))
const TextureTable =
	require(SharedFolder:WaitForChild("Systems"):WaitForChild("Render"):WaitForChild("Texture"):WaitForChild("TextureTable"))
const EcsStorage = require(script.Parent.Parent:WaitForChild("EcsStorage"))
const ClientRemotes = require(script.Parent:WaitForChild("ClientRemotes"))
const PlayerClientSync = require(script.Parent:WaitForChild("PlayerClientSync"))

-- Variables --
local Started = false :: boolean

-- Tables --
local ReplicationReceiver = {}

-- Local Functions --
local function applySyncedTextures(Entries: any)
	if type(Entries) ~= "table" then
		return
	end
	task.spawn(function()
		for _, Entry: any in ipairs(Entries :: { any }) do
			if type(Entry) == "table" and type(Entry.Id) == "number" and type(Entry.Url) == "string" then
				TextureTable.RegisterEntryWithId(Entry.Id, Entry.Url, Entry.Name)
			end
		end
	end)
end

-- Functions --

--[=[
	Binds client remote handlers for entity deltas, textures, and player registry sync,
	then requests the initial server snapshot.

	@param Storage EcsTypes.EcsStorageTable -- Client ECS storage.
	@param Linker any -- Client `OopLinker` instance.
	@param OnWorldChanged (() -> ())? -- Optional callback fired when replicated entities mutate.
]=]
function ReplicationReceiver.Start(
	Storage: EcsTypes.EcsStorageTable,
	Linker: any,
	OnWorldChanged: (() -> ())?
)
	if Started then
		return
	end
	Started = true

	const LocalPlayer = Players.LocalPlayer :: Player?
	const LocalUserId = if LocalPlayer then LocalPlayer.UserId else 0 :: number
	const State = ReplicationCodec.CreateReceiverState(Storage, LocalUserId)
	const Remotes = ClientRemotes.Resolve()

	Remotes.TextureSyncRemote.OnClientEvent:Connect(applySyncedTextures)

	Remotes.PlayerRegistryRemote.OnClientEvent:Connect(function(Entries: any)
		if type(Entries) == "table" then
			PlayerClientSync.ApplyRegistryEntries(Entries, Storage, Linker, LocalUserId)
		end
	end)

	Remotes.ReplicateRemote.OnClientEvent:Connect(function(Payload: buffer)
		const Applied = ReplicationCodec.DecodePacketIntoStorage(State, Payload)
		if Applied > 0 then
			EcsStorage.SyncReplicatedCount(Storage.EntityCount or 0)
			if OnWorldChanged then
				OnWorldChanged()
			end
		end
	end)

	Remotes.TextureSyncRemote:FireServer()
	Remotes.PlayerRegistryRemote:FireServer()
	Remotes.ReplicateRemote:FireServer()
end

return ReplicationReceiver
