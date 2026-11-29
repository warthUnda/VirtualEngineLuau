--!strict
--!native
--!optimize 2

--[=[
	@class SharedGameplayClientFacadesSpec
	Client-side TestEZ specification verifying `SharedGameplay` facades for headless
	rendering, camera, player, game objects, BVH, HashGrid, and Box queries.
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
	const RenderFacade = require(SystemsFacades:WaitForChild("Render"))
	const BvhFacade = require(SystemsFacades:WaitForChild("Bvh"))
	const HashGridFacade = require(SystemsFacades:WaitForChild("HashGrid"))
	const ControllerTheoryFacade = require(SystemsFacades:WaitForChild("ControllerTheory"))
	const ReplicationFacade = require(SystemsFacades:WaitForChild("Replication"))

	const CameraFacade = require(SubSystemsFacades:WaitForChild("Camera"))
	const GameObjectFacade = require(SubSystemsFacades:WaitForChild("GameObject"))
	const PlayerFacade = require(SubSystemsFacades:WaitForChild("Player"))
	const OopLinkerFacade = require(SubSystemsFacades:WaitForChild("OopLinker"))
	const BoxFacade = require(SubSystemsFacades:WaitForChild("Box"))

	const SettingsComponent = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Ecs"))
	const ComponentLibrary = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Ecs"):WaitForChild("ComponentLibrary"))

	describe("SharedGameplay Client Facade Integration", function()
		it("renders an isolated scene through the Render facade without workers", function()
			const IsolatedStorage = SettingsComponent.CreateStorage(8)
			const EntityId = SettingsComponent.AllocateEntity(IsolatedStorage)
			ComponentLibrary.AddSettingsComponent(EntityId, IsolatedStorage)
			ComponentLibrary.AddPositionComponent(Vector3.new(0, 0, -10), EntityId, IsolatedStorage)
			ComponentLibrary.AddSizeComponent(Vector3.new(4, 4, 2), EntityId, IsolatedStorage)
			ComponentLibrary.AddDirectionComponent(
				Vector3.new(1, 0, 0),
				Vector3.new(0, 1, 0),
				Vector3.new(0, 0, -1),
				EntityId,
				IsolatedStorage
			)
			ComponentLibrary.AddVisualComponent(200, 120, 80, EntityId, IsolatedStorage)

			const HostFolder = Instance.new("Folder")
			const RendererObj = RenderFacade.NewRenderer({
				Width = 48,
				Height = 48,
				GuiName = "SharedGameplayFacadeSpecGui",
				Storage = IsolatedStorage,
				MatchViewportAspect = false,
			})
			RenderFacade.InitRenderer(RendererObj, HostFolder, false)
			const Drawn = RenderFacade.DrawFrame(RendererObj, IsolatedStorage, 1, CFrame.new(0, 0, 0), 70)
			expect(Drawn).to.equal(true)
			expect(RendererObj.PixelBuffer ~= nil).to.equal(true)

			RenderFacade.DestroyRenderer(RendererObj)
			HostFolder:Destroy()
		end)

		it("integrates Player, GameObject, OopLinker, Bvh, HashGrid, and Box facades", function()
			const Storage = SettingsComponent.CreateStorage(8)
			const FloorId = SettingsComponent.AllocateEntity(Storage)
			ComponentLibrary.AddSettingsComponent(FloorId, Storage)
			ComponentLibrary.AddPositionComponent(Vector3.new(0, -1, 0), FloorId, Storage)
			ComponentLibrary.AddSizeComponent(Vector3.new(40, 2, 40), FloorId, Storage)
			ComponentLibrary.AddDirectionComponent(
				Vector3.new(1, 0, 0),
				Vector3.new(0, 1, 0),
				Vector3.new(0, 0, -1),
				FloorId,
				Storage
			)

			const BvhRoot = BvhFacade.BuildFromStorage(Storage, 1)
			const Grid = HashGridFacade.New(Storage)
			HashGridFacade.Rebuild(Grid, Storage, 1)
			expect(BoxFacade.HasPartsInRadius(Vector3.new(0, 0, 0), 4, Grid)).to.equal(true)

			const Linker = OopLinkerFacade.New(nil, true)
			const Enemy = GameObjectFacade.NewEnemy({ Position = Vector3.new(0, 4, -12) })
			OopLinkerFacade.AddStandalone(Linker, Enemy)

			const PlayerObj = PlayerFacade.New(true)
			PlayerFacade.Initialize(PlayerObj, Vector3.new(0, 4, 0))
			const CanSee = GameObjectFacade.HasLineOfSight(PlayerObj:GetEyePosition(), Enemy:GetPosition(), 100, BvhRoot)
			expect(CanSee).to.equal(true)

			expect(type(ReplicationFacade.IsEnabled())).to.equal("boolean")
			expect(ControllerTheoryFacade.GetRendererScore() >= 1).to.equal(true)
			expect(CameraFacade.GetActiveCamera()).to.be.ok()

			OopLinkerFacade.ReleaseStandalone(Linker, Enemy)
			Enemy:Destroy()
			PlayerFacade.Shutdown(PlayerObj)
			OopLinkerFacade.Destroy(Linker)
			HashGridFacade.Destroy(Grid)
		end)
	end)
end
