--!strict
--!native
--!optimize 2

--[=[
	@class PlayerConfig
	Configuration constants for multiplayer `PlayerService` ECS entity syncing
	and network replication remotes.
]=]

local PlayerConfig = {}

PlayerConfig.PlayerRenderSize = Vector3.new(2.0, 5.0, 2.0) :: Vector3
PlayerConfig.PlayerDefaultColor = Color3.fromRGB(90, 170, 255) :: Color3
PlayerConfig.PlayerDefaultSpawnPosition = Vector3.new(0, 10, 0) :: Vector3
PlayerConfig.PlayerEyeOffset = 1.5 :: number

PlayerConfig.CoreEventsFolderName = "CoreEvents" :: string
PlayerConfig.ReplicateRemoteEventName = "ReplicateEntitiesEvent" :: string
PlayerConfig.ObserverRemoteEventName = "ObserverStateEvent" :: string
PlayerConfig.TextureSyncRemoteEventName = "TextureSyncEvent" :: string
PlayerConfig.PlayerStateRemoteEventName = "PlayerStateEvent" :: string
PlayerConfig.PlayerRegistryRemoteEventName = "PlayerRegistryEvent" :: string

PlayerConfig.PlayerSyncInterval = 0.05 :: number
PlayerConfig.PlayerStatePayloadBytes = 20 :: number

PlayerConfig.ObserverSyncInterval = 0.05 :: number
PlayerConfig.ObserverHeartbeatInterval = 0.50 :: number
PlayerConfig.ObserverMinPositionDeltaSq = 0.25 :: number
PlayerConfig.ObserverMinLookDeltaSq = 0.0004 :: number
PlayerConfig.ObserverMinFovDelta = 0.5 :: number

PlayerConfig.MaxEntitiesPerReplicationPacket = 256 :: number
PlayerConfig.StaticStreamRadius = 320 :: number

return PlayerConfig
