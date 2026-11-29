--!strict
--!native
--!optimize 2

--[=[
	@class ReplicationReceiver
	Client-side binary delta receiver applying server entity packets, synced
	`TextureTable` entries, and `PlayerService` registry updates into `EcsStorage`.
]=]

const Players = game:GetService("Players") :: Players
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const ReplicationCodec = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Replication"):WaitForChild("ReplicationCodec"))
const TextureTable = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Render"):WaitForChild("Texture"):WaitForChild("TextureTable"))
const PlayerService = require(SharedFolder:WaitForChild("SubSystems"):WaitForChild("Player"):WaitForChild("PlayerService"))
const EcsStorage = require(script.Parent.Parent:WaitForChild("EcsStorage"))
const ClientRemotes = require(script.Parent:WaitForChild("ClientRemotes"))

local Started = false :: boolean

local ReplicationReceiver = {}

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
			PlayerService.ApplyRegistryEntries(Entries, Storage, Linker, LocalUserId)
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
