--!strict
--!native
--!optimize 2

--[=[
	@class ClientRemotes
	Client-side lookup for `CoreEvents` replication remotes.
]=]

const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

const PlayerConfig = require(game:GetService("ReplicatedStorage"):WaitForChild("SharedGameplay"):WaitForChild("Configs"):WaitForChild("PlayerConfig"))

export type ClientRemoteSet = {
	ReplicateRemote: RemoteEvent,
	TextureSyncRemote: RemoteEvent,
	PlayerRegistryRemote: RemoteEvent,
	ObserverStateRemote: UnreliableRemoteEvent,
	PlayerStateRemote: UnreliableRemoteEvent,
}

local CachedRemotes: ClientRemoteSet? = nil

local ClientRemotes = {}

function ClientRemotes.Resolve(): ClientRemoteSet
	if CachedRemotes ~= nil then
		return CachedRemotes
	end
	const Folder = ReplicatedStorage:WaitForChild(PlayerConfig.CoreEventsFolderName) :: Folder
	const Resolved: ClientRemoteSet = {
		ReplicateRemote = Folder:WaitForChild(PlayerConfig.ReplicateRemoteEventName) :: RemoteEvent,
		TextureSyncRemote = Folder:WaitForChild(PlayerConfig.TextureSyncRemoteEventName) :: RemoteEvent,
		PlayerRegistryRemote = Folder:WaitForChild(PlayerConfig.PlayerRegistryRemoteEventName) :: RemoteEvent,
		ObserverStateRemote = Folder:WaitForChild(PlayerConfig.ObserverRemoteEventName) :: UnreliableRemoteEvent,
		PlayerStateRemote = Folder:WaitForChild(PlayerConfig.PlayerStateRemoteEventName) :: UnreliableRemoteEvent,
	}
	CachedRemotes = Resolved
	return Resolved
end

return ClientRemotes
