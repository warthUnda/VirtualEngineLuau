local RunService = game:GetService("RunService")

if not game:IsLoaded() then
	game.Loaded:Wait()
end

local EcsStorage = require(game.StarterPlayer.StarterPlayerScripts.Client.EcsStorage)
local Renderer = require(game.StarterPlayer.StarterPlayerScripts.Client.Renderer)

local Count = EcsStorage.PopulateStorageFromWorkspace()
print("[VirtualEngine] Loaded ECS entities from workspace:", Count)

workspace.DescendantAdded:Connect(function(descendant)
	EcsStorage.AddPart(descendant)
end)

local RendererInstance = Renderer.new()
RendererInstance:Initialize()

RunService.RenderStepped:Connect(function()
	EcsStorage.UpdateMovingParts()
	RendererInstance:DrawFrame(EcsStorage.GetStorage())
end)