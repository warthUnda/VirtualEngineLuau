--!strict
--!native
--!optimize 2

--[=[
	@class WorkspaceCleanupSpec
	Server-side TestEZ specification verifying delayed workspace cleanup and
	decoupling of `ServerEcsStorage` from workspace part movement/deletion.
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
	const ServerScriptService = game:GetService("ServerScriptService") :: ServerScriptService

	-- Static References --
	const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
	const ConfigsFolder = SharedFolder:WaitForChild("Configs")
	const SystemsFolder = SharedFolder:WaitForChild("Systems")
	const ServerFolder = ServerScriptService:WaitForChild("Server")

	-- Libraries --
	const EcsConfigs = require(ConfigsFolder:WaitForChild("EcsConfigs"))
	const ComponentLibrary = require(SystemsFolder:WaitForChild("Ecs"):WaitForChild("ComponentLibrary"))
	const WorkspaceCleanup = require(ServerFolder:WaitForChild("WorkspaceCleanup"))
	const ServerEcsStorage = require(ServerFolder:WaitForChild("Replication"):WaitForChild("ServerEcsStorage"))

	describe("WorkspaceCleanup & ServerEcsStorage Decoupling", function()
		it("configures a 5-second workspace cleanup delay and destroys parts, models, and folders while keeping Terrain and Camera", function()
			expect((EcsConfigs :: { [string]: any }).WorkspaceCleanupDelay).to.equal(5)

			const MockRoot = Instance.new("Folder")
			const PartChild = Instance.new("Part")
			PartChild.Parent = MockRoot

			const ModelChild = Instance.new("Model")
			const NestedPart = Instance.new("Part")
			NestedPart.Parent = ModelChild
			ModelChild.Parent = MockRoot

			const FolderChild = Instance.new("Folder")
			const NestedFolderPart = Instance.new("Part")
			NestedFolderPart.Parent = FolderChild
			FolderChild.Parent = MockRoot

			const CameraChild = Instance.new("Camera")
			CameraChild.Parent = MockRoot

			expect(WorkspaceCleanup.ShouldDestroyInstance(workspace.Terrain)).to.equal(false)
			expect(WorkspaceCleanup.ShouldDestroyInstance(CameraChild)).to.equal(false)
			expect(WorkspaceCleanup.ShouldDestroyInstance(PartChild)).to.equal(true)
			expect(WorkspaceCleanup.ShouldDestroyInstance(ModelChild)).to.equal(true)
			expect(WorkspaceCleanup.ShouldDestroyInstance(FolderChild)).to.equal(true)

			const DestroyedCount = WorkspaceCleanup.ClearWorkspace(MockRoot)
			expect(DestroyedCount).to.equal(3)
			expect(#MockRoot:GetChildren()).to.equal(1)
			expect(CameraChild.Parent).to.equal(MockRoot)
			expect(NestedPart.Parent).to.equal(nil)
			expect(NestedFolderPart.Parent).to.equal(nil)

			MockRoot:Destroy()
		end)

		it("keeps ServerEcsStorage untied from workspace part movement and deletion after registration", function()
			const TempPart = Instance.new("Part")
			TempPart.Anchored = false
			TempPart.Size = Vector3.new(2, 2, 2)
			TempPart.CFrame = CFrame.new(12, 34, -56)
			TempPart.Parent = workspace

			const EntityId = ServerEcsStorage.RegisterPart(TempPart)
			expect(EntityId > 0).to.equal(true)

			const Storage = ServerEcsStorage.GetStorage()
			TempPart.CFrame = CFrame.new(90, 80, 70)
			ServerEcsStorage.StepMovingParts()

			const Pos = ComponentLibrary.ReadPositionComponent(EntityId, Storage)
			expect(math.abs(Pos.X - 12) < 1e-3 and math.abs(Pos.Y - 34) < 1e-3).to.equal(true)

			TempPart:Destroy()
			ServerEcsStorage.StepMovingParts()
			expect(ComponentLibrary.IsAlive(EntityId, Storage)).to.equal(true)

			ServerEcsStorage.FreeEntity(EntityId)
			expect(ComponentLibrary.IsAlive(EntityId, Storage)).to.equal(false)
		end)
	end)
end
