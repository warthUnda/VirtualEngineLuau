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
local EcsConfigs = require(game.ReplicatedStorage.Shared.Configs.EcsConfigs)
local OopLinker = require(game.ReplicatedStorage.Shared.Systems.OopLinker)
local HealthBar = require(script.Parent.HealthBar)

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

-- freed entities have to give their oop slot back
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

-- the entity registered right before this one, so we have two to compare
local PreviousHandle: EcsStorage.EntityHandle? = nil

workspace.DescendantAdded:Connect(function(descendant)
	-- AddPart ignores anything that isn't a BasePart so we can call it on everything
	-- (it used to sit inside the IsA("Part") check so MeshParts never got registered)
	if not EcsStorage.AddPart(descendant) then
		return
	end

	if not descendant:IsA("Part") then
		return
	end

	-- use the real entity id, ids get reused now so a counter doesn't match anymore
	local Handle = EcsStorage.GetHandleFromPart(descendant :: BasePart)
	if not Handle then
		return
	end

	OopLinkerInstance:AddOopObjectToEcs(SimpleOopObject.new(), Handle.Id)

	-- only compare if the previous one is still the same entity
	if PreviousHandle and EcsStorage.IsAlive(PreviousHandle) then
		-- these are entity ids, IsA looks up the oop object of each
		if OopLinkerInstance:IsA(PreviousHandle.Id, Handle.Id) then
			local LinkedObject = OopLinkerInstance:GetOopObjectFromEcs(Handle.Id)
			if LinkedObject then
				LinkedObject:SayHi()
			end
		end
	end

	PreviousHandle = Handle
end)

local RendererInstance = Renderer.New({
	Storage = EcsStorage.GetStorage(),
})
RendererInstance:Init()

local PlayerInstance = Player.new()
PlayerInstance:Initialize()

-- Combat first, it connects its listener and then asks the server for everyones health
Combat.Initialize()
HealthBar.Initialize()

RunService.RenderStepped:Connect(function(dt: number)
	EcsStorage.UpdateMovingParts()
	PlayerInstance:Step(dt)
	RendererInstance:DrawFrame(EcsStorage.GetStorage(), EcsStorage.GetEntityCount())
end)
