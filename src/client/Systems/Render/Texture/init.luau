--!strict
--!native
--!optimize 2

--[=[
	@class Texture
	Client renderer texture & `EditableImage` frame synchronizer broadcasting
	`TextureTable` buffers and active display targets to `RenderWorkers` Actors.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const RenderRoot = script.Parent

-- Libraries --
const RenderConfig = require(SharedFolder:WaitForChild("Configs"):WaitForChild("RenderConfig"))
const TextureTable =
	require(SharedFolder:WaitForChild("Systems"):WaitForChild("Render"):WaitForChild("Texture"):WaitForChild("TextureTable"))
const RenderWorkerGateway = require(RenderRoot:WaitForChild("Rasterizer"):WaitForChild("RenderWorkerGateway"))

-- Configs --
const TEXTURE_SYNC_BROADCAST_FRAMES = RenderConfig.TextureSyncBroadcastFrames :: number

-- Tables --
local Texture = {
	TextureTable = TextureTable,
	GetVersion = TextureTable.GetVersion,
	GetAllCachedBuffers = TextureTable.GetAllCachedBuffers,
	TranslateNameToId = TextureTable.TranslateNameToId,
}

-- Functions --

--[=[
	Synchronizes newly decoded `TextureTable` buffers and target `EditableImage`
	references across parallel `WorkerActors` for the active frame.

	@param State any -- Active `RenderObject` state table.
]=]
function Texture.SyncForFrame(State: any)
	const WorkerActors = State.WorkerActors :: { Actor }
	const CurrentTextureVersion = TextureTable.GetVersion() :: number
	if CurrentTextureVersion ~= State.LastTextureVersion then
		State.LastTextureVersion = CurrentTextureVersion
		State.LoadedTextureBuffers = TextureTable.GetAllCachedBuffers()
		State.PendingTextureSyncFrames = TEXTURE_SYNC_BROADCAST_FRAMES
	end
	if State.PendingImageSyncFrames > 0 and State.EditableImage then
		State.PendingImageSyncFrames -= 1
		RenderWorkerGateway.BroadcastTargetImage(WorkerActors, State.EditableImage)
	end
	if State.PendingTextureSyncFrames > 0 and State.LoadedTextureBuffers then
		State.PendingTextureSyncFrames -= 1
		RenderWorkerGateway.BroadcastTextures(WorkerActors, State.LoadedTextureBuffers)
	end
end

return Texture
