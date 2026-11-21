local RunService = game:GetService("RunService")

if not game:IsLoaded() then
	game.Loaded:Wait()
end

local EcsStorage = require(game.StarterPlayer.StarterPlayerScripts.Client.EcsStorage)
local Player = require(game.StarterPlayer.StarterPlayerScripts.Client.Player)
local Renderer = require(game.StarterPlayer.StarterPlayerScripts.Client.Renderer)
local Combat = require(game.StarterPlayer.StarterPlayerScripts.Client.Combat)

local Count = EcsStorage.PopulateStorageFromWorkspace()
print("[VirtualEngine] Loaded ECS entities from workspace:", Count)

workspace.DescendantAdded:Connect(function(descendant)
	EcsStorage.AddPart(descendant)
end)

local RendererInstance = Renderer.new()
RendererInstance:Initialize()

local PlayerInstance = Player.new()
PlayerInstance:Initialize()

Combat.Initialize()

RunService.RenderStepped:Connect(function(dt: number)
	EcsStorage.UpdateMovingParts()
	PlayerInstance:Step(dt)
	RendererInstance:DrawFrame(EcsStorage.GetStorage())
end)