--!strict
--!native
--!optimize 2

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
	const ConfigsFolder = SharedFolder:WaitForChild("Configs")
	const SystemsFolder = SharedFolder:WaitForChild("Systems")
	const SubSystemsFolder = SharedFolder:WaitForChild("SubSystems")

	-- Libraries --
	const EcsConfigs = require(ConfigsFolder:WaitForChild("EcsConfigs"))
	const SettingsComponent = require(SystemsFolder:WaitForChild("Ecs"))
	const ComponentLibrary = require(SystemsFolder:WaitForChild("Ecs"):WaitForChild("ComponentLibrary"))
	const OopLinker = require(SubSystemsFolder:WaitForChild("OopLinker"))
	const GameObject = require(SubSystemsFolder:WaitForChild("GameObject"))
	const SpriteGameObject = require(SubSystemsFolder:WaitForChild("GameObject"):WaitForChild("SpriteGameObject"))

	describe("ECS Bitfield, 4-Byte RGBA Visuals & Storage Lifecycle", function()
		it("uses 4-byte aligned RGBA visual stride", function()
			expect(EcsConfigs.VisualStride).to.equal(4)
		end)

		it("allocates isolated storage with metadata buffers and free-slot reuse", function()
			const Storage = SettingsComponent.CreateStorage(32)
			expect(Storage.ActiveFlags).to.be.ok()
			expect(Storage.DirtyFlags).to.be.ok()
			expect(Storage.VersionBuffer).to.be.ok()
			expect(Storage.FreeSlots).to.be.ok()

			const Id1 = SettingsComponent.AllocateEntity(Storage)
			const Id2 = SettingsComponent.AllocateEntity(Storage)
			expect(Id1).to.equal(1)
			expect(Id2).to.equal(2)
			expect(Storage.EntityCount).to.equal(2)
			expect(Storage.ActiveEntityCount).to.equal(2)
			expect(SettingsComponent.IsAlive(Id1, Storage.Settings)).to.equal(true)
			expect(buffer.readu8(Storage.ActiveFlags :: buffer, 0)).to.equal(1)

			const Removed = SettingsComponent.DespawnEntity(Id1, Storage)
			expect(Removed).to.equal(true)
			expect(SettingsComponent.IsAlive(Id1, Storage.Settings)).to.equal(false)
			expect(buffer.readu8(Storage.ActiveFlags :: buffer, 0)).to.equal(0)
			expect(Storage.ActiveEntityCount).to.equal(1)

			const ReusedId = SettingsComponent.AllocateEntity(Storage)
			expect(ReusedId).to.equal(1)
			expect(Storage.EntityCount).to.equal(2)
			expect(Storage.ActiveEntityCount).to.equal(2)
		end)

		it("packs and reads TextureId in Settings without clobbering ShapeId or OopId", function()
			const Storage = SettingsComponent.CreateStorage(16)
			const Id = SettingsComponent.AllocateEntity(Storage)

			ComponentLibrary.SetShapeId(3, Id, Storage)
			ComponentLibrary.SetTextureId(142, Id, Storage)
			ComponentLibrary.SetOopId(511, Id, Storage)

			expect(ComponentLibrary.GetShapeId(Id, Storage)).to.equal(3)
			expect(ComponentLibrary.GetTextureId(Id, Storage)).to.equal(142)
			expect(ComponentLibrary.GetOopId(Id, Storage)).to.equal(511)
			expect(ComponentLibrary.ShouldRender(Id, Storage)).to.equal(true)

			const Raw = ComponentLibrary.ReadSettingsComponent(Id, Storage)
			expect(SettingsComponent.ExtractTextureId(Raw)).to.equal(142)

			ComponentLibrary.SetTextureId(0 / 0, Id, Storage)
			expect(ComponentLibrary.GetTextureId(Id, Storage)).to.equal(0)
		end)

		it("writes and reads 4-byte RGBA visual components with NaN sanitization", function()
			const Storage = SettingsComponent.CreateStorage(8)
			const Id = SettingsComponent.AllocateEntity(Storage)

			ComponentLibrary.AddVisualComponent(64, 128, 255, Id, Storage, 200)
			const R: number, G: number, B: number, A: number = ComponentLibrary.ReadVisualComponent(Id, Storage)
			expect(R).to.equal(64)
			expect(G).to.equal(128)
			expect(B).to.equal(255)
			expect(A).to.equal(200)

			ComponentLibrary.AddVisualComponent(0 / 0, -20, 999, Id, Storage)
			const R2: number, G2: number, B2: number, A2: number = ComponentLibrary.ReadVisualComponent(Id, Storage)
			expect(R2).to.equal(0)
			expect(G2).to.equal(0)
			expect(B2).to.equal(255)
			expect(A2).to.equal(255)
		end)
	end)

	describe("OopLinker Reverse Map, Free-List Protection & GameObject Inheritance", function()
		it("maintains O(1) EntityIdByOopId reverse lookup and skipped-ID protection", function()
			const Storage = SettingsComponent.CreateStorage(16)
			const Linker = OopLinker.new(Storage, true)
			const Ent1 = SettingsComponent.AllocateEntity(Storage)
			const Ent2 = SettingsComponent.AllocateEntity(Storage)

			const ObjA = GameObject.new({ Position = Vector3.new(1, 2, 3) })
			const OopId1 = Linker:AddOopObjectToEcs(ObjA, Ent1, Storage) :: number
			expect(OopId1).to.equal(1)
			expect(Linker:GetEntityIdFromOopId(OopId1)).to.equal(Ent1)

			const ObjSkipped = GameObject.new({ Position = Vector3.new(4, 5, 6) })
			const Assigned = Linker:SetOopObjectAtId(5, ObjSkipped, Ent2, Storage)
			expect(Assigned).to.equal(true)
			expect(Linker:GetEntityIdFromOopId(5)).to.equal(Ent2)

			const NextObj = GameObject.new()
			const AllocatedAfterSkip = Linker:AddStandaloneOopObject(NextObj) :: number
			expect(AllocatedAfterSkip).never.to.equal(1)
			expect(AllocatedAfterSkip).never.to.equal(5)

			Linker:RemoveOopObjectFromEcs(Ent1, Storage)
			expect(Linker:GetEntityIdFromOopId(OopId1)).to.equal(0)
			Linker:Destroy()
		end)

		it("resolves prototype-chain IsA for SpriteGameObject and GameObject", function()
			const Storage = SettingsComponent.CreateStorage(8)
			const Linker = OopLinker.new(Storage, true)
			const Ent = SettingsComponent.AllocateEntity(Storage)
			const Sprite = SpriteGameObject.new({
				Position = Vector3.new(0, 5, 0),
				Size = Vector3.new(4, 4, 1),
				TextureName = "studs",
				BillboardMode = "Cylindrical",
			})

			Linker:AddOopObjectToEcs(Sprite, Ent, Storage)
			expect(Linker:IsA(Ent, "SpriteGameObject", Storage)).to.equal(true)
			expect(Linker:IsA(Ent, "GameObject", Storage)).to.equal(true)
			expect(Linker:IsA(Ent, "UnrelatedClass", Storage)).to.equal(false)
			Linker:Destroy()
		end)
	end)
end
