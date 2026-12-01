--!strict
--!native
--!optimize 2

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage
const RunService = game:GetService("RunService") :: RunService

if not game:IsLoaded() then
	game.Loaded:Wait()
end

-- Static References --
const ClientFolder = script.Parent
const ClientGameplayFolder = ClientFolder.Parent:WaitForChild("ClientGameplay")
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const ConfigsFolder = SharedFolder:WaitForChild("Configs")
const SystemsFolder = SharedFolder:WaitForChild("Systems")
const SubSystemsFolder = SharedFolder:WaitForChild("SubSystems")

-- Libraries --
const EcsConfigs = require(ConfigsFolder:WaitForChild("EcsConfigs"))
const EcsStorage = require(ClientFolder:WaitForChild("EcsStorage"))
const Player = require(SubSystemsFolder:WaitForChild("Player"))
const CameraService = require(SubSystemsFolder:WaitForChild("Camera"):WaitForChild("CameraService"))
const CameraStore = require(SubSystemsFolder:WaitForChild("Camera"):WaitForChild("CameraStore"))
const Combat = require(ClientGameplayFolder:WaitForChild("Combat"))
const EnemyGameplay = require(ClientGameplayFolder:WaitForChild("Enemies"))
const RendererLifecycleHelper =
	require(SystemsFolder:WaitForChild("Render"):WaitForChild("Renderer"):WaitForChild("RendererLifecycleHelper"))
const Shadows = require(SystemsFolder:WaitForChild("Render"):WaitForChild("Shadows"))
const BVH = require(SystemsFolder:WaitForChild("Bvh"))
const ControllerTheory = require(SystemsFolder:WaitForChild("ControllerTheory"))
const AtmosphereShadowRep = ControllerTheory.AtmosphereShadowRep
const HealthBar = require(ClientGameplayFolder:WaitForChild("UI"):WaitForChild("HealthBar"))
const Sun = require(ClientFolder:WaitForChild("Sun"))
const SkyOcclusion = require(ClientFolder:WaitForChild("SkyOcclusion"))
const HashGrid = require(SystemsFolder:WaitForChild("HashGrid"))
const OopLinker = require(SubSystemsFolder:WaitForChild("OopLinker"))
const ReplicationReceiver = require(ClientFolder:WaitForChild("Replication"):WaitForChild("ReplicationReceiver"))
const ReplicationSender = require(ClientFolder:WaitForChild("Replication"):WaitForChild("ReplicationSender"))

-- Configs --
const REPLICATION_ENABLED = EcsConfigs.ReplicationEnabled :: boolean
const PLAYER_CENTER_TO_FEET = 3 :: number

-- Local Functions --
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

-- Variables --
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

const RendererInstance = RendererLifecycleHelper.New({
	Storage = EcsStorage.GetStorage(),
})
RendererInstance:Init()
Sun.Initialize()

const HashGridService = HashGrid.new(EcsStorage.GetStorage())
const SpawnPosition = getSpawnPosition()
const PlayerInstance = Player.new()
PlayerInstance:Initialize(SpawnPosition)

const EnemyController = EnemyGameplay.New()
task.spawn(function()
	EnemyController:SpawnEnemies(OopLinkerInstance, SpawnPosition, BvhRoot)
end)

Combat.Initialize(PlayerInstance, function(AimDirection: Vector3)
	EnemyController:HandlePlayerAttack(PlayerInstance, AimDirection, BvhRoot)
end)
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

	debug.profilebegin("EnemyGameplay_Step")
	EnemyController:Step(Dt, PlayerInstance, BvhRoot, SpawnPosition)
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
