local RunService = game:GetService("RunService")

if not game:IsLoaded() then
	game.Loaded:Wait()
end

local EcsConfigs = require(game.ReplicatedStorage.Shared.Configs.EcsConfigs)
local OopLinker = require(game.ReplicatedStorage.Shared.Systems.OopLinker)

local EcsStorage = require(game.StarterPlayer.StarterPlayerScripts.Client.EcsStorage)
local Player = require(game.StarterPlayer.StarterPlayerScripts.Client.Player)
local Renderer = require(game.StarterPlayer.StarterPlayerScripts.Client.Renderer)
local Combat = require(game.StarterPlayer.StarterPlayerScripts.Client.Combat)

local SimpleOopObject = {}
SimpleOopObject.__index = SimpleOopObject

function SimpleOopObject.new()
	local self = setmetatable({
		ClassName = "SimpleOopObject",
	}, SimpleOopObject)
	return self
end

function SimpleOopObject:SayHi()
	print("hi")
end

local Count = EcsStorage.PopulateStorageFromWorkspace()
print("[VirtualEngine] Loaded ECS entities from workspace:", Count)

local OopLinkerInstance = OopLinker.new(EcsStorage.GetStorage())
if Count > 0 then
	local TargetEntityId = 1
	local SimpleInstance = SimpleOopObject.new()
	local OopId = OopLinkerInstance:AddOopObjectToEcs(SimpleInstance, TargetEntityId)

	if OopId then
		local LinkedObject = OopLinkerInstance:GetOopObjectFromEcs(TargetEntityId)
		if LinkedObject then
			LinkedObject:SayHi()
		end

		local PositionBuffer = EcsStorage.GetStorage().Position
		local PositionOffset = (TargetEntityId - 1) * EcsConfigs.PositionStride
		local EntityPosition = Vector3.new(
			buffer.readf32(PositionBuffer, PositionOffset),
			buffer.readf32(PositionBuffer, PositionOffset + 4),
			buffer.readf32(PositionBuffer, PositionOffset + 8)
		)
		print("[VirtualEngine] ECS entity position:", EntityPosition)
	end
end

local i = 1
workspace.DescendantAdded:Connect(function(descendant)
	if descendant:IsA("Part") then
		EcsStorage.AddPart(descendant)
		local SimpleInstance = SimpleOopObject.new()
		local oopId = OopLinkerInstance:AddOopObjectToEcs(SimpleInstance, i)
		local secondId = OopLinkerInstance:AddOopObjectToEcs(SimpleInstance, i + 1)

		local oopInstance = OopLinkerInstance:GetOopObjectFromEcs(oopId, EcsStorage.GetStorage())
		local secondinstance = OopLinker:GetOopObjectFromEcs(secondId, EcsStorage.GetStorage())

		if OopLinkerInstance:IsA(oopInstance, secondinstance) then
			secondinstance:SayHi()
		end

		i += 1
	end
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
