local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

if not game:IsLoaded() then
	game.Loaded:Wait()
end

local ClientFolder = script.Parent
local ClientGameplayFolder = ClientFolder.Parent:WaitForChild("ClientGameplay")
local SharedFolder = ReplicatedStorage:WaitForChild("Shared")
local SystemsFolder = SharedFolder:WaitForChild("Systems")
local SubSystemsFolder = SharedFolder:WaitForChild("SubSystems")

local Bvh = require(ReplicatedStorage.Shared.Systems.Bvh)
local EcsStorage = require(ClientFolder.EcsStorage)
local Player = require(SubSystemsFolder:WaitForChild("Player"))
local CameraService = require(SubSystemsFolder:WaitForChild("Camera"):WaitForChild("CameraService"))
local CameraStore = require(SubSystemsFolder:WaitForChild("Camera"):WaitForChild("CameraStore"))
local Combat = require(ClientGameplayFolder:WaitForChild("Combat"))
local Renderer = require(SystemsFolder:WaitForChild("Render"))
local BVH = require(SystemsFolder:WaitForChild("Bvh"))
local ComponentLibrary = require(SystemsFolder:WaitForChild("Ecs"):WaitForChild("ComponentLibrary"))
local SettingsComponent = require(SystemsFolder:WaitForChild("Ecs"))
local VerticeFile = require(SystemsFolder:WaitForChild("Render"):WaitForChild("Core"):WaitForChild("VerticeFile"))
local HealthBar = require(ClientGameplayFolder:WaitForChild("UI"):WaitForChild("HealthBar"))
local Sun = require(script.Parent.Sun) -- NEW
local HashGrid = require(SystemsFolder:WaitForChild("HashGrid"))
local Box = require(SubSystemsFolder:WaitForChild("Box"))
local OopLinker = require(SubSystemsFolder:WaitForChild("OopLinker"))
local SpriteGameObject = require(SubSystemsFolder:WaitForChild("GameObject"):WaitForChild("SpriteGameObject"))

local CAMERA_QUERY_DISTANCE = 10
local CAMERA_QUERY_SIZE = Vector3.new(10, 10, 10)
local function BuildBvhFromStorage(): BVH.Node?
	local Storage = EcsStorage.GetStorage()
	local EntityCount = EcsStorage.GetEntityCount()
	local Triangles: { BVH.Triangle } = {}

	for EntityId = 1, EntityCount do
		local Settings = ComponentLibrary.ReadSettingsComponent(EntityId, Storage)
		if bit32.band(Settings, SettingsComponent.RenderMask) ~= SettingsComponent.RenderMask then
			continue
		end

		local Size = ComponentLibrary.ReadSizeComponent(EntityId, Storage)
		if Size.X <= 0 or Size.Y <= 0 or Size.Z <= 0 then
			continue
		end

		local ShapeId =
			bit32.band(bit32.rshift(Settings, SettingsComponent.ShapeIdBitOffset), SettingsComponent.MaxShapeId)
		local ShapeMesh = VerticeFile.GetShapeData(ShapeId)

		local Position = ComponentLibrary.ReadPositionComponent(EntityId, Storage)
		local RightVector, UpVector, LookVector = ComponentLibrary.ReadDirectionComponent(EntityId, Storage)
		local HalfSize = Size * 0.5
		local WorldRight = RightVector * HalfSize.X
		local WorldUp = UpVector * HalfSize.Y
		local WorldLook = LookVector * HalfSize.Z

		local WorldVertices = table.create(ShapeMesh.VertexCount) :: { Vector3 }
		for VertexIndex = 1, ShapeMesh.VertexCount do
			local LocalVert = ShapeMesh.LocalVertices[VertexIndex]
			WorldVertices[VertexIndex] = Position
				+ WorldRight * LocalVert.x
				+ WorldUp * LocalVert.y
				+ WorldLook * LocalVert.z
		end

		for _, Face in ShapeMesh.Faces do
			local V0 = WorldVertices[(Face.V0ByteOffset // 12) + 1]
			local V1 = WorldVertices[(Face.V1ByteOffset // 12) + 1]
			local V2 = WorldVertices[(Face.V2ByteOffset // 12) + 1]
			table.insert(Triangles, BVH.NewTriangle(V0, V1, V2))

			if Face.V3ByteOffset >= 0 then
				local V3 = WorldVertices[(Face.V3ByteOffset // 12) + 1]
				table.insert(Triangles, BVH.NewTriangle(V0, V2, V3))
			end
		end
	end

	if #Triangles == 0 then
		return nil
	end

	return BVH.Build(Triangles)
end

local Count = EcsStorage.PopulateStorageFromWorkspace()
print("[VirtualEngine] Loaded ECS entities from workspace:", Count)

local BvhRoot = BuildBvhFromStorage()
local BvhDirty = false

workspace.DescendantAdded:Connect(function(descendant)
	if EcsStorage.AddPart(descendant) then
		BvhDirty = true
	end
end)

EcsStorage.EntityFreed:Connect(function()
	BvhDirty = true
end)

local RendererInstance = Renderer.New({
	Storage = EcsStorage.GetStorage(),
})
RendererInstance:Init()
Sun.Initialize() -- NEW

local HashGridService = HashGrid.new(EcsStorage.GetStorage())

-- start standing on the spawn pad, not at (0,0,0) which is empty void on this map
local PLAYER_CENTER_TO_FEET = 3 -- same as FEET_OFFSET in Collision
local function GetSpawnPosition(): Vector3
	local Spawn = workspace:FindFirstChildWhichIsA("SpawnLocation", true)
	if Spawn then
		local PadTop = Spawn.Position.Y + Spawn.Size.Y * 0.5
		return Vector3.new(Spawn.Position.X, PadTop + PLAYER_CENTER_TO_FEET + 0.1, Spawn.Position.Z)
	end
	return Vector3.new(0, 10, 0)
end

local PlayerInstance = Player.new()
PlayerInstance:Initialize(GetSpawnPosition())

local OopLinkerInstance = OopLinker.new(EcsStorage.GetStorage())
OopLinkerInstance:ConnectEntityFreed(EcsStorage.EntityFreed)

local TestSprite: SpriteGameObject.SpriteGameObject? = nil
local TestSpriteAngle = 0
local TEST_SPRITE_CENTER = Vector3.new(0, 6, -14)
local TEST_SPRITE_RADIUS = 6
local TEST_SPRITE_SPEED = 1.5

task.spawn(function()
	local CreatedSprite = SpriteGameObject.new({
		Position = TEST_SPRITE_CENTER + Vector3.new(TEST_SPRITE_RADIUS, 0, 0),
		Size = Vector3.new(5, 5, 1),
		TextureUrl = "rbxassetid://106274802885406",
		TextureName = "TestOrbitSprite",
		BillboardMode = "Cylindrical",
	})
	OopLinkerInstance:AddStandaloneOopObject(CreatedSprite)
	TestSprite = CreatedSprite
	print("[Main] Spawned TestOrbitSprite | TextureId:", CreatedSprite:GetTextureId(), "| Loaded:", CreatedSprite:GetTextureBuffer() ~= nil)
end)

-- Combat first, it connects its listener and then asks the server for everyones health
Combat.Initialize()
HealthBar.Initialize()
HashGridService:Rebuild(EcsStorage.GetStorage(), EcsStorage.GetEntityCount())

RunService.RenderStepped:Connect(function(dt: number)
	debug.profilebegin("Main_RenderStepped")

	debug.profilebegin("EcsStorage_UpdateMovingParts")
	EcsStorage.UpdateMovingParts()
	if TestSprite then
		TestSpriteAngle += dt * TEST_SPRITE_SPEED
		local Offset = Vector3.new(
			math.cos(TestSpriteAngle) * TEST_SPRITE_RADIUS,
			0,
			math.sin(TestSpriteAngle) * TEST_SPRITE_RADIUS
		)
		TestSprite:SetPosition(TEST_SPRITE_CENTER + Offset)
		TestSprite:SetDirection(Vector3.new(-math.sin(TestSpriteAngle), 0, math.cos(TestSpriteAngle)))
	end
	debug.profileend()

	debug.profilebegin("Renderer_DrawFrame_1")
	RendererInstance:DrawFrame(EcsStorage.GetStorage(), EcsStorage.GetEntityCount())
	debug.profileend()

	debug.profilebegin("Sun_Step")
	Sun.Step(dt, RendererInstance, EcsStorage.GetStorage(), EcsStorage.GetEntityCount()) -- NEW, after DrawFrame
	debug.profileend()

	-- bvh and grid have to be rebuilt together, collision uses both
	if BvhDirty then
		debug.profilebegin("BVH_Rebuild")
		BvhRoot = BuildBvhFromStorage()
		HashGridService:Rebuild(EcsStorage.GetStorage(), EcsStorage.GetEntityCount())
		BvhDirty = false
		debug.profileend()
	end

	debug.profilebegin("Player_Step")
	PlayerInstance:Step(dt, BvhRoot, HashGridService)
	debug.profileend()

	debug.profilebegin("CameraService_Step")
	CameraService:Step(dt)
	debug.profileend()

	debug.profilebegin("Renderer_DrawFrame_2")
	RendererInstance:DrawFrame(EcsStorage.GetStorage(), EcsStorage.GetEntityCount())
	debug.profileend()

	debug.profilebegin("SpatialQueries")
	local CameraCFrame = CameraStore.GetCameraTable().CameraCFrame
	local QueryPosition = CameraCFrame.Position + CameraCFrame.LookVector * CAMERA_QUERY_DISTANCE

	if BvhRoot then
		local Hit = BVH.raycast(BvhRoot, CameraCFrame.Position, CameraCFrame.LookVector)
		if Hit then
		end
	end
	debug.profileend()

	debug.profileend() -- Main_RenderStepped
end)