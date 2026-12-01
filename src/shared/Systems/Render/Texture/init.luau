--!strict
--!native
--!optimize 2

--[=[
	@class Texture
	Texture subsystem entrypoint exposed to `RendererFlow`.
	Re-exports `TextureTable` and synchronizes texture caches + target `EditableImage`
	across parallel worker Actors when versions change.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const RenderRoot = SharedFolder:WaitForChild("Systems"):WaitForChild("Render")

-- Libraries --
const RenderConfig = require(SharedFolder:WaitForChild("Configs"):WaitForChild("RenderConfig"))
const TextureTable = require(script:WaitForChild("TextureTable"))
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
-- ============================================================================
-- 1. RENDERERFLOW ENTRYPOINT
-- ============================================================================

--[=[
	Checks for texture table updates and broadcasts target `EditableImage` + cached
	texture buffers to parallel workers when pending.
	@param State any -- Renderer instance state.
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
