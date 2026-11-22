local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

if not game:IsLoaded() then
	game.Loaded:Wait()
end

local ClientFolder = script.Parent
local EcsStorage = require(ClientFolder.EcsStorage)
local Player = require(ClientFolder.Player)
local Combat = require(ClientFolder.Combat)
local Renderer = require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Systems"):WaitForChild("Render"))

local Count = EcsStorage.PopulateStorageFromWorkspace()
print("[VirtualEngine] Loaded ECS entities from workspace:", Count)

workspace.DescendantAdded:Connect(function(descendant)
	EcsStorage.AddPart(descendant)
end)

local RendererInstance = Renderer.New({
	Storage = EcsStorage.GetStorage(),
})
RendererInstance:Init()

local PlayerInstance = Player.new()
PlayerInstance:Initialize()

Combat.Initialize()

RunService.RenderStepped:Connect(function(dt: number)
	EcsStorage.UpdateMovingParts()
	PlayerInstance:Step(dt)
	RendererInstance:DrawFrame(EcsStorage.GetStorage(), EcsStorage.GetEntityCount())
end)
