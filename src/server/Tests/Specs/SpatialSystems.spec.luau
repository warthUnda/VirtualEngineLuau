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
	end)
end
