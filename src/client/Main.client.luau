--!strict
--!native
--!optimize 2

const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage
const RunService = game:GetService("RunService") :: RunService

if not game:IsLoaded() then
	game.Loaded:Wait()
end

const ClientFolder = script.Parent
const ClientGameplayFolder = ClientFolder.Parent:WaitForChild("ClientGameplay")
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const ConfigsFolder = SharedFolder:WaitForChild("Configs")
const SystemsFolder = SharedFolder:WaitForChild("Systems")
const SubSystemsFolder = SharedFolder:WaitForChild("SubSystems")

const EcsConfigs = require(ConfigsFolder:WaitForChild("EcsConfigs"))
const EcsStorage = require(ClientFolder:WaitForChild("EcsStorage"))
const Player = require(SubSystemsFolder:WaitForChild("Player"))
const CameraService = require(SubSystemsFolder:WaitForChild("Camera"):WaitForChild("CameraService"))
const CameraStore = require(SubSystemsFolder:WaitForChild("Camera"):WaitForChild("CameraStore"))
const Combat = require(ClientGameplayFolder:WaitForChild("Combat"))
const Renderer = require(SystemsFolder:WaitForChild("Render"))
const Shadows = require(SystemsFolder:WaitForChild("Render"):WaitForChild("Controller"):WaitForChild("Shadows"))
const BVH = require(SystemsFolder:WaitForChild("Bvh"))
const ControllerTheory = require(SystemsFolder:WaitForChild("ControllerTheory"))
const AtmosphereShadowRep = ControllerTheory.AtmosphereShadowRep
const HealthBar = require(ClientGameplayFolder:WaitForChild("UI"):WaitForChild("HealthBar"))
const Sun = require(ClientFolder:WaitForChild("Sun"))
const SkyOcclusion = require(ClientFolder:WaitForChild("SkyOcclusion"))
const HashGrid = require(SystemsFolder:WaitForChild("HashGrid"))
const OopLinker = require(SubSystemsFolder:WaitForChild("OopLinker"))
const SpriteGameObject = require(SubSystemsFolder:WaitForChild("GameObject"):WaitForChild("SpriteGameObject"))
const ReplicationReceiver = require(ClientFolder:WaitForChild("Replication"):WaitForChild("ReplicationReceiver"))
const ReplicationSender = require(ClientFolder:WaitForChild("Replication"):WaitForChild("ReplicationSender"))

const REPLICATION_ENABLED = EcsConfigs.ReplicationEnabled :: boolean
const PLAYER_CENTER_TO_FEET = 3 :: number
const TEST_SPRITE_CENTER = Vector3.new(0, 6, -14)
const TEST_SPRITE_RADIUS = 6 :: number
const TEST_SPRITE_SPEED = 1.5 :: number

local function rebuildTriangleBvh(): BVH.Node?
	return BVH.BuildFromStorage(EcsStorage.GetStorage(), EcsStorage.GetEntityCount())
end

local function getSpawnPosition(): Vector3
	const Spawn = workspace:FindFirstChildWhichIsA("SpawnLocation", true)
	if Spawn then
		const PadTop = Spawn.Position.Y + Spawn.Size.Y * 0.5 :: number
		return Vector3.new(Spawn.Position.X, PadTop + PLAYER_CENTER_TO_FEET + 0.1, Spawn.Position.Z)
	end
	return Vector3.new(0, 10, 0)
end

local BvhDirty = false :: boolean
const OopLinkerInstance = OopLinker.new(EcsStorage.GetStorage())
OopLinkerInstance:ConnectEntityFreed(EcsStorage.EntityFreed)

if REPLICATION_ENABLED then
	ReplicationReceiver.Start(EcsStorage.GetStorage(), OopLinkerInstance, function()
		BvhDirty = true
	end)
else
	const Count = EcsStorage.PopulateStorageFromWorkspace()
	print("[VirtualEngine] Loaded ECS entities from workspace:", Count)
	workspace.DescendantAdded:Connect(function(Descendant: Instance)
		if EcsStorage.AddPart(Descendant) then
			BvhDirty = true
		end
	end)
end

local BvhRoot = rebuildTriangleBvh()

EcsStorage.EntityFreed:Connect(function()
	BvhDirty = true
end)

ControllerTheory.Initialize()

const RendererInstance = Renderer.New({
	Storage = EcsStorage.GetStorage(),
})
RendererInstance:Init()
Sun.Initialize()

const HashGridService = HashGrid.new(EcsStorage.GetStorage())
const PlayerInstance = Player.new()
PlayerInstance:Initialize(getSpawnPosition())

local TestSprite: SpriteGameObject.SpriteGameObject? = nil
local TestSpriteAngle = 0 :: number

task.spawn(function()
	const CreatedSprite = SpriteGameObject.new({
		Position = TEST_SPRITE_CENTER + Vector3.new(TEST_SPRITE_RADIUS, 0, 0),
		Size = Vector3.new(5, 5, 1),
		TextureUrl = "rbxassetid://106274802885406",
		TextureName = "TestOrbitSprite",
		BillboardMode = "Cylindrical",
	})
	OopLinkerInstance:AddStandaloneOopObject(CreatedSprite)
	TestSprite = CreatedSprite
end)

Combat.Initialize()
HealthBar.Initialize()
HashGridService:Rebuild(EcsStorage.GetStorage(), EcsStorage.GetEntityCount())

RunService.RenderStepped:Connect(function(Dt: number)
	debug.profilebegin("Main_RenderStepped")
	ControllerTheory.BeginFrame()
	AtmosphereShadowRep.ApplyBudgets(Shadows, SkyOcclusion)

	debug.profilebegin("EcsStorage_UpdateMovingParts")
	if not REPLICATION_ENABLED then
		EcsStorage.UpdateMovingParts()
	end
	if TestSprite then
		TestSpriteAngle += Dt * TEST_SPRITE_SPEED
		const Offset = Vector3.new(
			math.cos(TestSpriteAngle) * TEST_SPRITE_RADIUS,
			0,
			math.sin(TestSpriteAngle) * TEST_SPRITE_RADIUS
		)
		TestSprite:SetPosition(TEST_SPRITE_CENTER + Offset)
		TestSprite:SetDirection(Vector3.new(-math.sin(TestSpriteAngle), 0, math.cos(TestSpriteAngle)))
	end
	debug.profileend()

	if BvhDirty then
		debug.profilebegin("BVH_Rebuild")
		BvhRoot = rebuildTriangleBvh()
		HashGridService:Rebuild(EcsStorage.GetStorage(), EcsStorage.GetEntityCount())
		BvhDirty = false
		debug.profileend()
	end

	debug.profilebegin("Player_Step")
	PlayerInstance:Step(Dt, BvhRoot, HashGridService)
	debug.profileend()

	debug.profilebegin("CameraService_Step")
	CameraService:Step(Dt)
	debug.profileend()

	if REPLICATION_ENABLED then
		ReplicationSender.Step(Dt, PlayerInstance.Data.Position, EcsStorage.GetStorage(), OopLinkerInstance)
	end

	debug.profilebegin("Renderer_DrawFrame")
	RendererInstance:DrawFrame(EcsStorage.GetStorage(), EcsStorage.GetEntityCount())
	debug.profileend()

	debug.profilebegin("Sun_Step")
	const AtmoStart = os.clock() :: number
	Sun.Step(Dt, RendererInstance, EcsStorage.GetStorage(), EcsStorage.GetEntityCount())
	AtmosphereShadowRep.ReportFeedback(os.clock() - AtmoStart)
	debug.profileend()

	debug.profilebegin("SpatialQueries")
	const CameraCFrame = CameraStore.GetCameraTable().CameraCFrame
	if BvhRoot then
		BVH.raycast(BvhRoot, CameraCFrame.Position, CameraCFrame.LookVector)
	end
	debug.profileend()

	ControllerTheory.EndFrame(Dt)
	debug.profileend()
end)
