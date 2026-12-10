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

	const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage
	const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
	const SystemsFolder = SharedFolder:WaitForChild("Systems")
	const SubSystemsFolder = SharedFolder:WaitForChild("SubSystems")

	const TriangleBvh = require(SystemsFolder:WaitForChild("Bvh"))
	const HashGrid = require(SystemsFolder:WaitForChild("HashGrid"))
	const HashGridVoxelizer = require(SystemsFolder:WaitForChild("HashGrid"):WaitForChild("HashGridVoxelizer"))
	const Box = require(SubSystemsFolder:WaitForChild("Box"))
	const EntityBvh = require(SystemsFolder:WaitForChild("Render"):WaitForChild("Culling"):WaitForChild("EntityBvh"))
	const VerticeFile = require(SystemsFolder:WaitForChild("Render"):WaitForChild("Geometry"):WaitForChild("Vertice"):WaitForChild("VerticeFile"))
	const TestHelper = require(script.Parent.Parent:WaitForChild("TestHelper"))

	describe("Flat-Buffer Triangle BVH (Systems/Bvh)", function()
		it("stores nodes and triangles in flat buffers while preserving BVH.Build and raycast contracts", function()
			const TriA = TriangleBvh.NewTriangle(Vector3.new(-5, 0, -5), Vector3.new(5, 0, -5), Vector3.new(5, 0, 5))
			const TriB = TriangleBvh.NewTriangle(Vector3.new(-5, 0, -5), Vector3.new(5, 0, 5), Vector3.new(-5, 0, 5))

			const Root = TriangleBvh.Build({ TriA, TriB })
			expect(typeof(Root.Nodes)).to.equal("buffer")
			expect(typeof(Root.Triangles)).to.equal("buffer")
			expect(Root.TriCount).to.equal(2)
			expect((Root.min - Vector3.new(-5, 0, -5)).Magnitude).to.be.near(0, 1e-3)
			expect((Root.max - Vector3.new(5, 0, 5)).Magnitude).to.be.near(0, 1e-3)

			const Hit, Dist = TriangleBvh.raycast(Root, Vector3.new(0, 10, 0), Vector3.new(0, -1, 0), 50)
			expect(Hit).to.be.ok()
			expect(Dist).to.be.near(10, 1e-3)
			if Hit then
				expect((Hit.position - Vector3.new(0, 0, 0)).Magnitude).to.be.near(0, 1e-3)
				expect(Hit.normal.Y).to.be.near(1, 1e-3)
			end

			const MissHit, MissDist = TriangleBvh.raycast(Root, Vector3.new(0, 10, 0), Vector3.new(0, 1, 0), 50)
			expect(MissHit).to.equal(nil)
			expect(MissDist).to.equal(nil)
		end)

		it("builds directly from ECS storage buffers including cubes and wedges", function()
			const Storage = TestHelper.CreateTestStorage(16)
			TestHelper.SpawnEntity(Storage, CFrame.new(0, -1, 0), Vector3.new(40, 2, 40), VerticeFile.ShapeToId.Cube)
			TestHelper.SpawnEntity(Storage, CFrame.new(0, 2, -10), Vector3.new(6, 4, 6), VerticeFile.ShapeToId.Triangle)

			const Root = TriangleBvh.BuildFromStorage(Storage, 2)
			expect(Root).to.be.ok()
			if Root then
				expect(typeof(Root.Nodes)).to.equal("buffer")
				expect(typeof(Root.Triangles)).to.equal("buffer")

				const FloorHit, FloorDist = TriangleBvh.raycast(Root, Vector3.new(8, 10, 8), Vector3.new(0, -1, 0), 30)
				expect(FloorHit).to.be.ok()
				expect(FloorDist).to.be.near(10, 1e-3)

				const WedgeHit = TriangleBvh.raycast(Root, Vector3.new(0, 10, -10), Vector3.new(0, -1, 0), 30)
				expect(WedgeHit).to.be.ok()
				if WedgeHit then
					expect(WedgeHit.normal.Y > 0.5).to.equal(true)
				end
			end
		end)
	end)

	describe("HashGrid, Box & EntityBvh Spatial Queries", function()
		it("voxelizes oriented boxes into HashGrid and queries via Box.GetPartsInBox and GetPartsInBounds", function()
			const Storage = TestHelper.CreateTestStorage(16)
			const Id1 = TestHelper.SpawnEntity(Storage, CFrame.new(0, 4, 0), Vector3.new(4, 4, 4))
			const Id2 = TestHelper.SpawnEntity(
				Storage,
				CFrame.new(30, 4, 0) * CFrame.Angles(0, math.rad(35), 0),
				Vector3.new(6, 4, 6)
			)

			const Grid = HashGrid.new(Storage)
			const BoxesBuilt = Grid:Rebuild(Storage, 2)
			expect(BoxesBuilt > 0).to.equal(true)

			const NearOrigin = Box.GetPartsInBounds(Vector3.new(0, 4, 0), 5, Grid)
			expect(#NearOrigin).to.equal(1)
			expect(NearOrigin[1]).to.equal(Id1)

			const RotatedCF = CFrame.new(30, 4, 0) * CFrame.Angles(0, math.rad(35), 0)
			const InObb = Box.GetPartsInBox(
				RotatedCF.Position,
				RotatedCF.RightVector,
				RotatedCF.UpVector,
				RotatedCF.LookVector,
				Vector3.new(8, 6, 8),
				Grid
			)
			expect(#InObb).to.equal(1)
			expect(InObb[1]).to.equal(Id2)
			Grid:Destroy()
		end)

		it("updates and raycasts EntityBvh returning accurate hit distance", function()
			const Storage = TestHelper.CreateTestStorage(16)
			TestHelper.SpawnEntity(Storage, CFrame.new(0, 0, -20), Vector3.new(6, 6, 6))
			const CullTree = EntityBvh.new(16)
			const State = EntityBvh.Update(CullTree, Storage, 1)
			expect(State).to.equal("Rebuilt")

			const HitDist = EntityBvh.Raycast(
				CullTree,
				Storage,
				vector.create(0, 0, 0),
				vector.create(0, 0, -1),
				100,
				0.1
			)
			expect(HitDist).to.be.ok()
			expect(HitDist).to.be.near(17, 1e-3)

			const MissDist = EntityBvh.Raycast(
				CullTree,
				Storage,
				vector.create(0, 0, 0),
				vector.create(0, 0, 1),
				100,
				0.1
			)
			expect(MissDist).to.equal(nil)
		end)

		it("packs inline 8B HashGrid slots, fills full interior chunks, and raycasts closest multi-entity BVH hits", function()
			const VoxAny = HashGridVoxelizer :: any
			expect(VoxAny.HashSlotStride).to.equal(8)

			const Storage = TestHelper.CreateTestStorage(16)
			const BigId = TestHelper.SpawnEntity(Storage, CFrame.new(0, 24, 0), Vector3.new(48, 48, 48))
			const RotId = TestHelper.SpawnEntity(
				Storage,
				CFrame.new(0, 0, -14) * CFrame.Angles(0, math.rad(30), 0),
				Vector3.new(4, 4, 4)
			)
			const FarId = TestHelper.SpawnEntity(Storage, CFrame.new(0, 0, -30), Vector3.new(6, 6, 6))

			const Grid = HashGrid.new(Storage)
			const BoxCount = Grid:Rebuild(Storage, 3)
			expect(BoxCount > 8).to.equal(true)
			const CenterHits = Box.GetPartsInBox(
				Vector3.new(0, 24, 0),
				Vector3.new(1, 0, 0),
				Vector3.new(0, 1, 0),
				Vector3.new(0, 0, -1),
				Vector3.new(12, 12, 12),
				Grid
			)
			expect(#CenterHits >= 1).to.equal(true)
			expect(CenterHits[1]).to.equal(BigId)
			Grid:Destroy()

			const TriRoot = TriangleBvh.BuildFromStorage(Storage, 3)
			expect(TriRoot).to.be.ok()
			if TriRoot then
				const TriHit, TriDist = TriangleBvh.raycast(TriRoot, Vector3.new(0, 0, 0), Vector3.new(0, 0, -1), 100)
				expect(TriHit).to.be.ok()
				expect((TriDist :: number) < 13).to.equal(true)
			end

			const CullTree = EntityBvh.new(16)
			EntityBvh.Update(CullTree, Storage, 3)
			const Closest = EntityBvh.Raycast(CullTree, Storage, vector.create(0, 0, 0), vector.create(0, 0, -1), 100, 0.1)
			expect(Closest).to.be.ok()
			expect((Closest :: number) < 13).to.equal(true)
			expect(RotId > 0 and FarId > 0).to.equal(true)
		end)

		it("compacts TriangleBvh to 36B tris + trimmed Nodes + 0B retained scratch and HashGrid to u16 demand-grown voxels", function()
			const TriangleBvhHelper = require(SystemsFolder:WaitForChild("Bvh"):WaitForChild("TriangleBvhHelper")) :: any
			const HashGridConfigs = require(SharedFolder:WaitForChild("Configs"):WaitForChild("HashGridConfigs")) :: any

			expect(TriangleBvhHelper.TriStride).to.equal(36)
			const TriA = TriangleBvh.NewTriangle(Vector3.new(-6, 2, -6), Vector3.new(6, 2, -6), Vector3.new(6, 2, 6))
			const TriB = TriangleBvh.NewTriangle(Vector3.new(-6, 2, -6), Vector3.new(6, 2, 6), Vector3.new(-6, 2, 6))
			const Root = TriangleBvh.Build({ TriA, TriB })
			expect(buffer.len(Root.Triangles)).to.equal(Root.TriCount * 36)
			expect(buffer.len(Root.Nodes)).to.equal(Root.NodeCount * 32)
			expect(TriangleBvhHelper.GetRetainedScratchBytes()).to.equal(0)

			const TopHit = TriangleBvh.raycast(Root, Vector3.new(0, 10, 0), Vector3.new(0, -1, 0), 30)
			const BotHit = TriangleBvh.raycast(Root, Vector3.new(0, -6, 0), Vector3.new(0, 1, 0), 30)
			expect(TopHit ~= nil and TopHit.normal.Y > 0.99).to.equal(true)
			expect(BotHit ~= nil and BotHit.normal.Y < -0.99).to.equal(true)

			expect(HashGridConfigs.VoxelStride).to.equal(2)
			const Storage = TestHelper.CreateTestStorage(16)
			const SmallId = TestHelper.SpawnEntity(Storage, CFrame.new(-100, -20, 60), Vector3.new(8, 8, 8))
			const Grid = HashGrid.new(Storage)
			const InitBufLen = buffer.len(Grid.VoxelBuffer)
			expect(InitBufLen).to.equal((HashGridConfigs.InitialBoxes :: number) * 64 * 2)
			expect(buffer.len(Grid.HashSlots)).to.equal((HashGridConfigs.HashCapacity :: number) * 8)

			Grid:Rebuild(Storage, 1)
			const PackedWord = Grid:ReadVoxelAtWorldPosition(Vector3.new(-100, -20, 60))
			expect(PackedWord ~= 0).to.equal(true)
			expect(HashGridVoxelizer.ReadEcsId(PackedWord)).to.equal(SmallId)
			const Occ, LX, LY, LZ = HashGridVoxelizer.UnpackVoxelData(PackedWord)
			expect(Occ and LX >= 0 and LX < 4 and LY >= 0 and LY < 4 and LZ >= 0 and LZ < 4).to.equal(true)

			-- Trigger dynamic VoxelBuffer chunk growth (> 2048 chunks: 224^3 studs / 16^3 = 2744 chunks)
			const HugeId = TestHelper.SpawnEntity(Storage, CFrame.new(200, 120, 200), Vector3.new(224, 224, 224))
			const TotalBoxes = Grid:Rebuild(Storage, 2)
			expect(TotalBoxes > 2048).to.equal(true)
			expect(buffer.len(Grid.VoxelBuffer) > InitBufLen).to.equal(true)
			const HugeHits = Box.GetPartsInBounds(Vector3.new(200, 120, 200), 6, Grid)
			expect(#HugeHits).to.equal(1)
			expect(HugeHits[1]).to.equal(HugeId)
			Grid:Destroy()
		end)
	end)
end
