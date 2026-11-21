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

-- when an entity gets freed its oop slot has to be given back too
OopLinkerInstance:ConnectEntityFreed(EcsStorage.EntityFreed)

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

-- the entity that got registered right before the current one, so we have two to compare
local PreviousHandle: EcsStorage.EntityHandle? = nil

workspace.DescendantAdded:Connect(function(descendant)
	-- AddPart skips anything that isn't a BasePart, so it's fine to call it for every descendant.
	-- it used to be inside the IsA("Part") check below, which meant MeshParts never got registered
	if not EcsStorage.AddPart(descendant) then
		return
	end

	if not descendant:IsA("Part") then
		return
	end

	-- the entity id AddPart gave this part, not a counter, ids get reused now so a counter stops matching
	local Handle = EcsStorage.GetHandleFromPart(descendant :: BasePart)
	if not Handle then
		return
	end

	OopLinkerInstance:AddOopObjectToEcs(SimpleOopObject.new(), Handle.Id)

	-- only compare with the previous one if it's still the same entity and not a reused id
	if PreviousHandle and EcsStorage.IsAlive(PreviousHandle) then
		-- numbers here are entity ids, IsA looks up the oop object linked to each one
		if OopLinkerInstance:IsA(PreviousHandle.Id, Handle.Id) then
			local LinkedObject = OopLinkerInstance:GetOopObjectFromEcs(Handle.Id)
			if LinkedObject then
				LinkedObject:SayHi()
			end
		end
	end

	PreviousHandle = Handle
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