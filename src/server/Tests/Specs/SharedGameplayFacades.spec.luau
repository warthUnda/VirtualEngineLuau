--!strict
--!native
--!optimize 2

--[=[
	@class SharedGameplayFacadesSpec
	TestEZ specification for the `SharedGameplay` facade modules covering main systems
	(`Bvh`, `HashGrid`, `Render`, `Replication`, `ControllerTheory`) and subsystems
	(`Camera`, `GameObject`, `Player`, `OopLinker`, `Box`).
]=]

return function()
	const SpecEnv = getfenv() :: {
		describe: (string, () -> ()) -> (),
		it: (string, () -> ()) -> (),
		expect: (any) -> any,
	}
	const describe = SpecEnv.describe
	const it = SpecEnv.it
	const expect = SpecEnv.expect

	-- Services --
	const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

	-- Static References --
	const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
	const SharedGameplay = ReplicatedStorage:WaitForChild("SharedGameplay")
	const SystemsFacades = SharedGameplay:WaitForChild("Systems")
	const SubSystemsFacades = SharedGameplay:WaitForChild("SubSystems")

	-- Libraries --
	const BvhFacade = require(SystemsFacades:WaitForChild("Bvh"))
	const HashGridFacade = require(SystemsFacades:WaitForChild("HashGrid"))
	const RenderFacade = require(SystemsFacades:WaitForChild("Render"))
	const ReplicationFacade = require(SystemsFacades:WaitForChild("Replication"))
	const ControllerTheoryFacade = require(SystemsFacades:WaitForChild("ControllerTheory"))

	const CameraFacade = require(SubSystemsFacades:WaitForChild("Camera"))
	const GameObjectFacade = require(SubSystemsFacades:WaitForChild("GameObject"))
	const PlayerFacade = require(SubSystemsFacades:WaitForChild("Player"))
	const OopLinkerFacade = require(SubSystemsFacades:WaitForChild("OopLinker"))
	const BoxFacade = require(SubSystemsFacades:WaitForChild("Box"))

	const SettingsComponent = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Ecs"))
	const ComponentLibrary = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Ecs"):WaitForChild("ComponentLibrary"))
	const TestHelper = require(script.Parent.Parent:WaitForChild("TestHelper"))

	-- Functions --
	describe("SharedGameplay Main System Facades", function()
		it("exposes Bvh build, raycast, line-of-sight, wall distance, and ground height queries", function()
			const FloorA = BvhFacade.NewTriangle(Vector3.new(-20, 0, -20), Vector3.new(20, 0, -20), Vector3.new(20, 0, 20))
			const FloorB = BvhFacade.NewTriangle(Vector3.new(-20, 0, -20), Vector3.new(20, 0, 20), Vector3.new(-20, 0, 20))
			const WallA = BvhFacade.NewTriangle(Vector3.new(-5, 0, -10), Vector3.new(5, 0, -10), Vector3.new(5, 10, -10))
			const WallB = BvhFacade.NewTriangle(Vector3.new(-5, 0, -10), Vector3.new(5, 10, -10), Vector3.new(-5, 10, -10))

			const Root = BvhFacade.Build({ FloorA, FloorB, WallA, WallB })
			expect(BvhFacade.IsEmpty(Root)).to.equal(false)
			expect(BvhFacade.IsEmpty(nil)).to.equal(true)

			const Hit, Dist = BvhFacade.Raycast(Root, Vector3.new(0, 5, 0), Vector3.new(0, -1, 0), 20)
			expect(Hit).to.be.ok()
			expect(Dist).to.be.near(5, 1e-3)

			const GroundY = BvhFacade.GetGroundHeight(Root, 0, 8, 0, 20)
			expect(GroundY).to.be.near(0, 1e-3)

			const ClearSight, ClearDist = BvhFacade.HasLineOfSight(Root, Vector3.new(0, 3, 0), Vector3.new(0, 3, -5), 50)
			expect(ClearSight).to.equal(true)
			expect(ClearDist).to.be.near(5, 1e-3)

			const BlockedSight = BvhFacade.HasLineOfSight(Root, Vector3.new(0, 3, 0), Vector3.new(0, 3, -15), 50)
			expect(BlockedSight).to.equal(false)

			const WallDist = BvhFacade.GetWallDistance(Root, Vector3.new(0, 3, 0), Vector3.new(0, 0, -1), 50)
			expect(WallDist).to.be.near(10, 1e-3)
		end)

		it("exposes HashGrid lifecycle, chunk counts, and entity occupancy queries", function()
			const Storage = TestHelper.CreateTestStorage(16)
			const EntityId = TestHelper.SpawnEntity(Storage, CFrame.new(0, 4, 0), Vector3.new(6, 6, 6))

			const Grid = HashGridFacade.New(Storage)
			const BuiltBoxes = HashGridFacade.Rebuild(Grid, Storage, 1)
			expect(BuiltBoxes > 0).to.equal(true)
			expect(HashGridFacade.GetChunkCount(Grid)).to.equal(BuiltBoxes)
			expect(HashGridFacade.IsAtCapacity(Grid)).to.equal(false)
			expect(HashGridFacade.IsWorldPositionOccupied(Grid, Vector3.new(0, 4, 0))).to.equal(true)
			expect(HashGridFacade.ReadEntityIdAtWorldPosition(Grid, Vector3.new(0, 4, 0))).to.equal(EntityId)
			expect(HashGridFacade.IsWorldPositionOccupied(Grid, Vector3.new(200, 200, 200))).to.equal(false)

			const Near = HashGridFacade.GetPartsInBounds(Grid, Vector3.new(0, 4, 0), 5)
			expect(#Near).to.equal(1)
			expect(Near[1]).to.equal(EntityId)
			const InBox = HashGridFacade.GetPartsInBox(
				Grid,
				Vector3.new(0, 4, 0),
				Vector3.xAxis,
				Vector3.yAxis,
				Vector3.zAxis,
				Vector3.new(8, 8, 8)
			)
			expect(#InBox).to.equal(1)
			expect(InBox[1]).to.equal(EntityId)

			HashGridFacade.Clear(Grid)
			expect(HashGridFacade.GetChunkCount(Grid)).to.equal(0)
			HashGridFacade.Destroy(Grid)
		end)

		it("exposes Replication wire codecs, observer packing, and mode toggle", function()
			expect(type(ReplicationFacade.IsEnabled())).to.equal("boolean")
			expect(ReplicationFacade.HeaderBytes).to.equal(8)
			expect(ReplicationFacade.ObserverPayloadBytes).to.equal(56)

			const ServerStorage = TestHelper.CreateTestStorage(8)
			const ClientStorage = TestHelper.CreateTestStorage(8)
			const EntityId = TestHelper.SpawnEntity(ServerStorage, CFrame.new(6, 2, -12), Vector3.new(2, 2, 2))

			const Scratch = buffer.create(256)
			const EndOffset = ReplicationFacade.WriteEntityRecord(
				Scratch,
				ReplicationFacade.HeaderBytes,
				ServerStorage,
				EntityId,
				ReplicationFacade.MaskFullSpawn
			)
			const Packet = ReplicationFacade.FinalizePacket(Scratch, EndOffset, 1, 1, 1)

			const Receiver = ReplicationFacade.CreateReceiverState(ClientStorage, 0)
			const Applied = ReplicationFacade.ApplyPacket(Receiver, Packet)
			expect(Applied).to.equal(1)

			const ObserverBuf = buffer.create(ReplicationFacade.ObserverPayloadBytes)
			const Packed = ReplicationFacade.WriteObserverPayload(
				ObserverBuf,
				Vector3.new(1, 2, 3),
				Vector3.new(0, 0, -1),
				Vector3.new(0, 1, 0),
				Vector3.new(1, 0, 0),
				4,
				70
			)
			expect(Packed).to.equal(true)
			const Valid, Snapshot = ReplicationFacade.UnpackObserver(ObserverBuf)
			expect(Valid).to.equal(true)
			expect(Snapshot).to.be.ok()
		end)

		it("exposes ControllerTheory state, scores, weights, and resolution scaling", function()
			const PrevEnabled = ControllerTheoryFacade.IsEnabled()
			ControllerTheoryFacade.Initialize()
			ControllerTheoryFacade.SetEnabled(true)

			const Score = ControllerTheoryFacade.GetRendererScore()
			expect(Score >= 1 and Score <= 100).to.equal(true)
			const Scale = ControllerTheoryFacade.GetResolutionScale(100)
			expect(Scale).to.be.near(1, 1e-4)

			const ScaledW, ScaledH = ControllerTheoryFacade.InterpretResolution(640, 360, 100)
			expect(ScaledW).to.equal(640)
			expect(ScaledH).to.equal(360)

			const MaxRecompute, RebuildInterval, SkySamples = ControllerTheoryFacade.InterpretAtmosphere(100)
			expect(MaxRecompute > 0).to.equal(true)
			expect(RebuildInterval > 0).to.equal(true)
			expect(SkySamples).to.equal(17)

			ControllerTheoryFacade.SetEnabled(PrevEnabled)
		end)

		it("exposes Render facade for texture queries, shadow budget, and headless renderer", function()
			const PrevRecompute, PrevInterval = RenderFacade.GetShadowBudget()
			RenderFacade.SetShadowBudget(12, 10)
			const NextRecompute, NextInterval = RenderFacade.GetShadowBudget()
			expect(NextRecompute).to.equal(12)
			expect(NextInterval).to.equal(10)
			RenderFacade.SetShadowBudget(PrevRecompute, PrevInterval)

			const StudsId = RenderFacade.GetTextureIdByName("studs")
			expect(StudsId > 0).to.equal(true)
			expect(RenderFacade.GetTextureBuffer(StudsId)).to.be.ok()
			expect(RenderFacade.GetTextureUrl(StudsId)).to.equal("procedural://studs")

			const RendererObj = RenderFacade.NewRenderer({ Width = 32, Height = 32, MatchViewportAspect = false })
			expect(RendererObj.Width).to.equal(32)
			RenderFacade.DestroyRenderer(RendererObj)
		end)
	end)

	describe("SharedGameplay SubSystem Facades", function()
		it("exposes Camera facade for isolated camera creation and basis inspection", function()
			const Cam = CameraFacade.New(CFrame.new(2, 4, 6), 80)
			expect(CameraFacade.GetFOV(Cam)).to.equal(80)
			CameraFacade.SetFOV(90, Cam)
			expect(CameraFacade.GetFOV(Cam)).to.equal(90)

			const TargetCF = CFrame.new(10, 5, -3)
			CameraFacade.SetCFrame(TargetCF, Cam)
			expect((CameraFacade.GetCFrame(Cam).Position - Vector3.new(10, 5, -3)).Magnitude).to.be.near(0, 1e-4)
			expect(CameraFacade.GetLookVector()).to.be.ok()
			expect(CameraFacade.GetPosition()).to.be.ok()
			Cam:Destroy()
		end)

		it("exposes OopLinker facade for ECS linking, standalone objects, and IsA checks", function()
			const Storage = TestHelper.CreateTestStorage(16)
			const Linker = OopLinkerFacade.New(Storage, true)
			const EntityId = TestHelper.SpawnEntity(Storage, CFrame.new(0, 0, 0), Vector3.new(2, 2, 2))
			const Obj = GameObjectFacade.New({ Position = Vector3.new(1, 2, 3) })

			const OopId = OopLinkerFacade.LinkToEntity(Linker, Obj, EntityId, Storage)
			expect(OopId).to.be.ok()
			expect(OopLinkerFacade.GetFromEntity(Linker, EntityId, Storage)).to.equal(Obj)
			expect(OopLinkerFacade.GetEntityId(Linker, OopId :: number)).to.equal(EntityId)
			expect(OopLinkerFacade.IsA(Linker, EntityId, "GameObject", Storage)).to.equal(true)
			expect(OopLinkerFacade.UnlinkEntity(Linker, EntityId, Storage)).to.equal(true)
			expect(OopLinkerFacade.GetFromEntity(Linker, EntityId, Storage)).to.equal(nil)

			const StandaloneObj = GameObjectFacade.New()
			const StandaloneId = OopLinkerFacade.AddStandalone(Linker, StandaloneObj)
			expect(StandaloneId).to.be.ok()
			expect(OopLinkerFacade.ReleaseStandalone(Linker, StandaloneObj)).to.equal(true)
			expect(StandaloneObj.OopId).to.equal(nil)

			OopLinkerFacade.Destroy(Linker)
		end)

		it("exposes GameObject facade for Base/Sprite/Enemy creation and raycast hit selection", function()
			const Enemy = GameObjectFacade.NewEnemy({
				Position = Vector3.new(0, 5, -15),
				Size = Vector3.new(5, 5, 1),
				MaxHealth = 50,
			})
			expect(GameObjectFacade.IsA(Enemy, "EnemyGameObject")).to.equal(true)
			expect(GameObjectFacade.IsA(Enemy, "SpriteGameObject")).to.equal(true)
			expect(GameObjectFacade.IsA(Enemy, "GameObject")).to.equal(true)

			const HitEnemy, HitDist = GameObjectFacade.FindClosestEnemyHit(
				{ Enemy },
				Vector3.new(0, 5, 0),
				Vector3.new(0, 0, -1),
				100,
				nil
			)
			expect(HitEnemy).to.equal(Enemy)
			expect(HitDist).to.be.ok()

			const AabbHit = GameObjectFacade.IntersectRayAABB(
				Vector3.new(0, 0, 0),
				Vector3.new(0, 0, -1),
				Vector3.new(-2, -2, -12),
				Vector3.new(2, 2, -8),
				50
			)
			expect(AabbHit).to.be.near(8, 1e-3)

			Enemy:Destroy()
		end)

		it("exposes Player facade for isolated player lifecycle, health, and combat helpers", function()
			const PlayerObj = PlayerFacade.New(true)
			PlayerFacade.Initialize(PlayerObj, Vector3.new(0, 10, 0))
			expect(PlayerObj:IsAlive()).to.equal(true)
			expect(PlayerObj:GetHealth()).to.equal(PlayerObj:GetMaxHealth())

			const Dealt, NewHp = PlayerFacade.ComputeDamage(100, 25)
			expect(Dealt).to.equal(25)
			expect(NewHp).to.equal(75)

			const Healed, HealedHp = PlayerFacade.ComputeHeal(75, 100, 15)
			expect(Healed).to.equal(15)
			expect(HealedHp).to.equal(90)

			const Storage = SettingsComponent.CreateStorage(8)
			const Linker = OopLinkerFacade.New(Storage, true)
			const MockPlayer: any = { UserId = 999991, Name = "FacadeTester" }
			const Record = PlayerFacade.RegisterPlayer(MockPlayer, Storage, Linker)
			expect(Record).to.be.ok()
			expect(PlayerFacade.GetPlayerRecord(MockPlayer)).to.equal(Record)
			PlayerFacade.RemovePlayer(MockPlayer, Storage, Linker)
			expect(PlayerFacade.GetPlayerRecord(MockPlayer)).to.equal(nil)

			OopLinkerFacade.Destroy(Linker)
			PlayerFacade.Shutdown(PlayerObj)
		end)

		it("exposes Box facade for axis-aligned, oriented, radius, and snapshot spatial queries", function()
			const Storage = TestHelper.CreateTestStorage(16)
			const Id1 = TestHelper.SpawnEntity(Storage, CFrame.new(0, 4, 0), Vector3.new(4, 4, 4))
			const RotCF = CFrame.new(30, 4, 0) * CFrame.Angles(0, math.rad(45), 0)
			const Id2 = TestHelper.SpawnEntity(Storage, RotCF, Vector3.new(6, 4, 6))

			const Grid = HashGridFacade.New(Storage)
			HashGridFacade.Rebuild(Grid, Storage, 2)

			expect(BoxFacade.HasPartsInRadius(Vector3.new(0, 4, 0), 5, Grid)).to.equal(true)
			expect(BoxFacade.HasPartsInRadius(Vector3.new(100, 100, 100), 4, Grid)).to.equal(false)

			const AxisHits = BoxFacade.QueryAxisAlignedBox(Vector3.new(0, 4, 0), Vector3.new(6, 6, 6), Grid)
			expect(#AxisHits).to.equal(1)
			expect(AxisHits[1]).to.equal(Id1)

			const CopiedAxis = BoxFacade.CopyIds(AxisHits)
			const RotHits = BoxFacade.QueryBoxFromCFrame(RotCF, Vector3.new(8, 6, 8), Grid)
			expect(#RotHits).to.equal(1)
			expect(RotHits[1]).to.equal(Id2)
			expect(CopiedAxis[1]).to.equal(Id1)

			HashGridFacade.Destroy(Grid)
		end)
	end)

	describe("SharedGameplay Config Variables", function()
		it("ControllerTheory writes target FPS, headroom, and reserve in milliseconds and applies them live", function()
			const State = ControllerTheoryFacade.GetState()
			const PrevTargetFps = ControllerTheoryFacade.ControllerTargetFPS
			const PrevTargetFrameTime = ControllerTheoryFacade.ControllerTargetFrameTime
			const PrevHeadroom = ControllerTheoryFacade.ControllerHeadroomMs
			const PrevReserve = ControllerTheoryFacade.ControllerFreeTimeReserve
			const PrevRenderer = ControllerTheoryFacade.ControllerRendererWeight
			const PrevAtmosphere = ControllerTheoryFacade.ControllerAtmosphereWeight
			const PrevEnabled = ControllerTheoryFacade.ControllerEnabled

			expect(PrevTargetFps).to.equal(40)
			expect(PrevTargetFrameTime).to.be.near(0.025, 1e-9)
			expect(PrevHeadroom).to.equal(2)

			ControllerTheoryFacade.ControllerTargetFPS = 50
			ControllerTheoryFacade.ControllerHeadroomMs = 6
			ControllerTheoryFacade.Apply()
			expect(State.TargetFrameTime).to.be.near(0.020, 1e-9)
			expect(State.Headroom).to.be.near(0.006, 1e-9)
			expect(State.FreeTimeReserve).to.be.near(0.006, 1e-9)
			expect(State.UsableFrameTime).to.be.near(0.014, 1e-9)
			expect(ControllerTheoryFacade.GetUsableFrameTime()).to.be.near(0.014, 1e-9)

			ControllerTheoryFacade.ControllerTargetFrameTime = 0.025
			ControllerTheoryFacade.Apply()
			expect(State.TargetFrameTime).to.be.near(0.025, 1e-9)
			expect(ControllerTheoryFacade.ControllerTargetFPS).to.be.near(40, 1e-6)

			ControllerTheoryFacade.ControllerFreeTimeReserve = 4
			ControllerTheoryFacade.Apply()
			expect(ControllerTheoryFacade.ControllerFreeTimeReserve).to.equal(4)
			expect(State.FreeTimeReserve).to.be.near(0.004, 1e-9)
			expect(State.Headroom).to.be.near(0.004, 1e-9)
			expect(State.UsableFrameTime).to.be.near(0.021, 1e-9)

			ControllerTheoryFacade.ControllerRendererWeight = 3
			ControllerTheoryFacade.ControllerAtmosphereWeight = 1
			ControllerTheoryFacade.Apply()
			expect(State.Weights.Renderer).to.be.near(0.75, 1e-6)
			expect(State.Weights.Atmosphere).to.be.near(0.25, 1e-6)

			ControllerTheoryFacade.ControllerEnabled = true
			ControllerTheoryFacade.Apply()
			expect(ControllerTheoryFacade.IsEnabled()).to.equal(true)
			ControllerTheoryFacade.ControllerEnabled = false
			ControllerTheoryFacade.Apply()
			expect(ControllerTheoryFacade.IsEnabled()).to.equal(false)

			ControllerTheoryFacade.ControllerTargetFPS = PrevTargetFps
			ControllerTheoryFacade.ControllerTargetFrameTime = PrevTargetFrameTime
			ControllerTheoryFacade.ControllerHeadroomMs = PrevHeadroom
			ControllerTheoryFacade.ControllerFreeTimeReserve = PrevReserve
			ControllerTheoryFacade.ControllerRendererWeight = PrevRenderer
			ControllerTheoryFacade.ControllerAtmosphereWeight = PrevAtmosphere
			ControllerTheoryFacade.ControllerEnabled = PrevEnabled
			ControllerTheoryFacade.Apply()
		end)

		it("HashGrid re-lays out live grids when VoxelSize or VoxelsPerAxis change", function()
			const PrevSize = HashGridFacade.VoxelSize
			const PrevAxis = HashGridFacade.VoxelsPerAxis
			const Storage = TestHelper.CreateTestStorage(8)
			const EntityId = TestHelper.SpawnEntity(Storage, CFrame.new(0, 4, 0), Vector3.new(6, 6, 6))
			const Grid = HashGridFacade.New(Storage)
			HashGridFacade.Rebuild(Grid, Storage, 1)

			HashGridFacade.VoxelsPerAxis = 8
			HashGridFacade.VoxelSize = 2
			expect(HashGridFacade.GetBoxSize()).to.equal(16)
			expect(HashGridFacade.ReadEntityIdAtWorldPosition(Grid, Vector3.new(0, 4, 0))).to.equal(EntityId)
			expect(#HashGridFacade.GetPartsInBounds(Grid, Vector3.new(0, 4, 0), 5)).to.equal(1)

			HashGridFacade.VoxelsPerAxis = PrevAxis
			HashGridFacade.VoxelSize = PrevSize
			expect(HashGridFacade.GetBoxSize()).to.equal(PrevSize * PrevAxis)
			expect(HashGridFacade.ReadEntityIdAtWorldPosition(Grid, Vector3.new(0, 4, 0))).to.equal(EntityId)
			HashGridFacade.Destroy(Grid)
		end)

		it("Render, Camera and Player expose config variables", function()
			expect(RenderFacade.RenderTargetFPS).to.equal(0)
			expect(RenderFacade.RenderWidth >= 800).to.equal(true)
			expect(RenderFacade.RenderHeight >= 600).to.equal(true)
			expect(RenderFacade.ShadowMaxCasters >= 1).to.equal(true)
			expect(RenderFacade.ShadowDistance >= 180).to.equal(true)
			expect(RenderFacade.ShadowMaxReceivers >= 8).to.equal(true)
			const PrevBvh = RenderFacade.UseBvhCulling
			RenderFacade.UseBvhCulling = not PrevBvh
			expect(RenderFacade.UseBvhCulling).to.equal(not PrevBvh)
			RenderFacade.UseBvhCulling = PrevBvh

			const PrevFar = RenderFacade.CullingFarClip
			RenderFacade.CullingFarClip = 150
			expect(RenderFacade.CullingFarClip).to.equal(150)
			RenderFacade.CullingFarClip = PrevFar

			const PrevSens = CameraFacade.CameraLookSensitivity
			CameraFacade.CameraLookSensitivity = 0.005
			expect(CameraFacade.CameraLookSensitivity).to.equal(0.005)
			CameraFacade.CameraLookSensitivity = PrevSens

			const PrevSpeed = PlayerFacade.MoveSpeed
			PlayerFacade.MoveSpeed = 24
			expect(PlayerFacade.MoveSpeed).to.equal(24)
			PlayerFacade.MoveSpeed = PrevSpeed

			const PrevRadius = PlayerFacade.PlayerCollisionRadius
			PlayerFacade.PlayerCollisionRadius = 2
			expect(PlayerFacade.PlayerCollisionRadius).to.equal(2)
			PlayerFacade.PlayerCollisionRadius = PrevRadius
			expect(PlayerFacade.SlideSkinWidth >= 0).to.equal(true)
			expect(PlayerFacade.MaxEntitiesPerReplicationPacket >= 1).to.equal(true)
			expect(PlayerFacade.StaticStreamRadius >= 0).to.equal(true)
		end)
	end)
end