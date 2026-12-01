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
	const RenderFolder = SystemsFolder:WaitForChild("Render")
	const RenderCulling = RenderFolder:WaitForChild("Culling")
	const RenderGeometry = RenderFolder:WaitForChild("Geometry")
	const RenderRasterizer = RenderFolder:WaitForChild("Rasterizer")

	-- Libraries --
	const RenderConfig = require(ConfigsFolder:WaitForChild("RenderConfig"))
	const ComponentLibrary = require(SystemsFolder:WaitForChild("Ecs"):WaitForChild("ComponentLibrary"))
	const VerticeFile = require(RenderGeometry:WaitForChild("Vertice"):WaitForChild("VerticeFile"))
	const RenderMath = require(RenderGeometry:WaitForChild("RenderMath"))
	const RenderEmitHelper = require(RenderGeometry:WaitForChild("RenderStage"):WaitForChild("RenderEmitHelper"))
	const RenderEntityStageHelper =
		require(RenderGeometry:WaitForChild("RenderStage"):WaitForChild("RenderEntityStageHelper"))
	const EntityBvh = require(RenderCulling:WaitForChild("EntityBvh"))
	const ViewCulling = require(RenderCulling:WaitForChild("ViewCulling"))
	const WorkerScatterHelper = require(RenderRasterizer:WaitForChild("WorkerScatterHelper"))
	const WorkerPartitionHelper = require(RenderRasterizer:WaitForChild("WorkerPartitionHelper"))
	const TileRasterizerMath = require(RenderRasterizer:WaitForChild("TileRasterizerMath"))
	const TileEntryEvalHelper = require(RenderRasterizer:WaitForChild("TileEntryEvalHelper"))
	const TileBinningHelper = require(RenderRasterizer:WaitForChild("TileBinningHelper"))
	const TileTextureCache = require(RenderRasterizer:WaitForChild("TileTextureCache"))
	const TextureTable = require(RenderFolder:WaitForChild("Texture"):WaitForChild("TextureTable"))
	const Shadows = require(RenderFolder:WaitForChild("Shadows"))
	const ParallelWorkerHelper = require(RenderFolder:WaitForChild("Worker"):WaitForChild("ParallelWorkerHelper"))
	const TestHelper = require(script.Parent.Parent:WaitForChild("TestHelper"))

	-- Local Functions --
	local function buildCamera(Width: number, Height: number): RenderEntityStageHelper.CameraFrame
		const Focal: number, GuardX: number, GuardY: number = RenderMath.GetProjectionParameters(70, Width, Height)
		const CamAny: { [string]: any } = {
			Pos = vector.create(0, 0, 0), Right = vector.create(1, 0, 0), Up = vector.create(0, 1, 0), Look = vector.create(0, 0, -1),
			CamColX = vector.create(1, 0, 0), CamColY = vector.create(0, 1, 0), CamColZ = vector.create(0, 0, -1),
			FocalLength = Focal, GuardBandX = GuardX, GuardBandY = GuardY,
			Width = Width, Height = Height, HalfWidth = Width * 0.5, HalfHeight = Height * 0.5,
			PlaneLeft = vector.create(1, 0, GuardX), PlaneRight = vector.create(-1, 0, GuardX),
			PlaneBottom = vector.create(0, 1, GuardY), PlaneTop = vector.create(0, -1, GuardY),
			SunVec = vector.normalize(vector.create(-0.4, 0.85, -0.35)),
			AmbR = 0.3, AmbG = 0.3, AmbB = 0.3, DirR = 0.7, DirG = 0.7, DirB = 0.7,
		}
		return CamAny :: RenderEntityStageHelper.CameraFrame
	end

	local function createStageIO(Height: number, MaxTris: number)
		const Scratch: RenderEntityStageHelper.StageScratch = {
			ScreenVertices = buffer.create(VerticeFile.MaxShapeVertices * 12),
			ProjectedShapeVerts = buffer.create(VerticeFile.MaxShapeVertices * 12),
			ProjectedVertices = buffer.create(RenderConfig.MaxClipPolygonVertices * 24),
			ClipBufferA = buffer.create(RenderConfig.MaxClipPolygonVertices * 24),
			ClipBufferB = buffer.create(RenderConfig.MaxClipPolygonVertices * 24),
		}
		const Out: RenderEntityStageHelper.StageOutput = {
			UntexTris = buffer.create(MaxTris * 32), UntexBounds = buffer.create(MaxTris * 4), UntexCount = 0, MaxUntex = MaxTris,
			TexTris = buffer.create(MaxTris * 64), TexBounds = buffer.create(MaxTris * 4), TexCount = 0, MaxTex = MaxTris,
			RowWorkDiff = buffer.create((Height + 1) * 4),
		}
		return Scratch, Out
	end

	describe("WorkerScatterHelper & WorkerPartitionHelper Optimizations", function()
		it("preserves triangles assigned to worker 16 without 4-bit nibble overflow", function()
			const UntexTris, UntexBounds = buffer.create(32), buffer.create(4)
			buffer.writeu16(UntexBounds, 0, 60); buffer.writeu16(UntexBounds, 2, 63)
			buffer.writeu32(UntexTris, 24, 0xFF112233)
			const RowToWorker = buffer.create(64)
			buffer.fill(RowToWorker, 0, 16, 64)
			const OutUSlices, OutTSlices = {} :: { buffer }, {} :: { buffer }
			const OutUBytes, OutTBytes = table.create(16, 0) :: { number }, table.create(16, 0) :: { number }

			WorkerScatterHelper.ScatterDualChunksToWorkers({
				ChunkUntexTris = { UntexTris }, ChunkUntexBounds = { UntexBounds }, ChunkUntexCounts = { 1 },
				ChunkTexTris = { buffer.create(0) }, ChunkTexBounds = { buffer.create(0) }, ChunkTexCounts = { 0 },
				ChunkCount = 1, RowToWorker = RowToWorker, ActiveHeight = 64, WorkerCount = 16,
				OutUntexSlices = OutUSlices, OutUntexBytes = OutUBytes, OutTexSlices = OutTSlices, OutTexBytes = OutTBytes,
			})
			expect(OutUBytes[16]).to.equal(32)
			expect(buffer.readu32(OutUSlices[16], 24)).to.equal(0xFF112233)
		end)

		it("weights front-to-back stage chunks across 6 workers and tracks active diff row bounds", function()
			const Counts = table.create(6, 0) :: { number }
			const Dispatched = WorkerPartitionHelper.ComputeStageChunkCounts(600, 6, Counts)
			expect(Dispatched).to.equal(6)
			local Sum = 0
			for i = 1, 6 do Sum += Counts[i] end
			expect(Sum).to.equal(600)
			expect(Counts[1] < Counts[6]).to.equal(true)

			const State = ParallelWorkerHelper.CreateState()
			const DiffBytes = ParallelWorkerHelper.PrepareStageInput(
				State, buffer.create(12), buffer.create(12), buffer.create(36), buffer.create(4), buffer.create(4), 1, 64
			)
			buffer.writei32(State.StageRowWorkDiff, 20 * 4, 50)
			buffer.writei32(State.StageRowWorkDiff, 30 * 4, -50)
			const PackFn = ParallelWorkerHelper.PackStageOutput :: any
			const _, _, _, _, _, MinRow, MaxRow = PackFn(State, 0, 0, DiffBytes)
			expect(MinRow).to.equal(20)
			expect(MaxRow).to.equal(30)
		end)
	end)

	describe("Dirty EntityBvh, Single-Pass ViewCulling & Indexed Geometry Staging", function()
		it("skips static BVH refits in O(1), refits moved slots, and matches indexed staging bit-for-bit", function()
			const Storage = TestHelper.CreateTestStorage(16)
			const Id1 = TestHelper.SpawnEntity(Storage, CFrame.new(-3, 0, -14), Vector3.new(4, 4, 4), VerticeFile.ShapeToId.Cube, Color3.fromRGB(220, 90, 50))
			const StudsId = TextureTable.TranslateNameToId("studs")
			const Id2 = TestHelper.SpawnEntity(Storage, CFrame.new(3, 0, -20), Vector3.new(4, 4, 4), VerticeFile.ShapeToId.Sphere, Color3.new(1, 1, 1), StudsId)
			const FarOut = TestHelper.SpawnEntity(Storage, CFrame.new(200, 0, -14), Vector3.new(2, 2, 2))
			expect(Id1 > 0 and Id2 > 0 and FarOut > 0).to.equal(true)

			const CullTree = EntityBvh.new(16)
			expect(EntityBvh.Update(CullTree, Storage, 3)).to.equal("Rebuilt")
			expect(EntityBvh.Update(CullTree, Storage, 3)).to.equal("Clean")

			ComponentLibrary.AddPositionComponent(Vector3.new(-2, 0, -14), Id1, Storage)
			const UpdatedStatus = EntityBvh.Update(CullTree, Storage, 3)
			expect(UpdatedStatus == "Refit" or UpdatedStatus == "Rebuilt").to.equal(true)
			expect(EntityBvh.Update(CullTree, Storage, 3)).to.equal("Clean")

			const Cam = buildCamera(128, 128)
			const RawVis = EntityBvh.Cull(CullTree, Cam)
			expect(RawVis).to.equal(2)

			const ViewAny = ViewCulling :: { [string]: any }
			expect(type(ViewAny.PrepareFrontToBack)).to.equal("function")
			const SortedIds, FilteredCount, SubScratch = ViewAny.PrepareFrontToBack(CullTree, Storage, RawVis, Cam)
			const Packed, PackedCount = ViewCulling.PackFrontToBack(CullTree, Storage, RawVis, Cam)
			expect(FilteredCount).to.equal(PackedCount)

			const ScratchA, OutA = createStageIO(128, 256)
			const ScratchB, OutB = createStageIO(128, 256)
			const UA, TA = RenderEntityStageHelper.StageEntitiesDual(Packed :: any, Cam, ScratchA, OutA, PackedCount)
			const StageAny = RenderEntityStageHelper :: { [string]: any }
			expect(type(StageAny.StageIndexedEntities)).to.equal("function")
			const UB, TB = StageAny.StageIndexedEntities(Storage, SortedIds, FilteredCount, SubScratch, Cam, ScratchB, OutB)
			expect(UB).to.equal(UA)
			expect(TB).to.equal(TA)
			for ByteIdx = 0, UA * 32 - 4, 4 do
				expect(buffer.readu32(OutB.UntexTris, ByteIdx)).to.equal(buffer.readu32(OutA.UntexTris, ByteIdx))
			end
			for ByteIdx = 0, TA * 64 - 4, 4 do
				expect(buffer.readu32(OutB.TexTris, ByteIdx)).to.equal(buffer.readu32(OutA.TexTris, ByteIdx))
			end
		end)
	end)

	describe("Mesh Buffers, Tile Shader Alignment & Direct-to-Band FullCover", function()
		it("packs flat mesh buffers, aligns span chunks to 32/16, and writes FullCover textured tiles directly", function()
			expect(RenderConfig.SpanFarSubdivisionPixels).to.equal(32)
			expect(RenderConfig.SpanNearSubdivisionPixels).to.equal(16)

			const SphereMesh = VerticeFile.GetShapeData(VerticeFile.ShapeToId.Sphere) :: { [string]: any }
			expect(typeof(SphereMesh.VertexBuffer)).to.equal("buffer")
			expect(typeof(SphereMesh.FaceBuffer)).to.equal("buffer")

			RenderEmitHelper.SetLightColors(0.25, 0.25, 0.30, 0.70, 0.65, 0.60)
			const EmitAny = RenderEmitHelper :: { [string]: any }
			expect(type(EmitAny.PackLitColorFromNdl)).to.equal("function")
			const ExpectedLit = RenderEmitHelper.PackLitColor(200, 150, 100, 0.3 + 0.7 * 0.42)
			expect(EmitAny.PackLitColorFromNdl(200, 150, 100, 0.42)).to.equal(ExpectedLit)

			const StudsId = TextureTable.TranslateNameToId("studs")
			const StudsBuf = TextureTable.GetTextureBuffer(StudsId) :: buffer
			const NightShaded = TileTextureCache.GetShadedTexture(StudsBuf, 0xFF806040, 64, 64)
			expect(bit32.rshift(buffer.readu32(NightShaded, 0), 24)).to.equal(255)
			const TexA, TexB, TexC = buffer.create(64 * 64 * 4), buffer.create(64 * 64 * 4), buffer.create(64 * 64 * 4)
			buffer.writeu32(TexA, 0, 0xFF102030); buffer.writeu32(TexB, 0, 0xFF55AA11); buffer.writeu32(TexC, 0, 0xFFEE9922)
			TileTextureCache.GetShadedTexture(TexA, 0xFFCCCCCC, 64, 64)
			TileTextureCache.GetShadedTexture(TexB, 0xFFCCCCCC, 64, 64)
			TileTextureCache.GetShadedTexture(TexC, 0xFFCCCCCC, 64, 64)
			expect(TileTextureCache.FindCached(TexA, 0x00CCCCCC, 64 * 64 * 4) ~= nil).to.equal(true)

			const Storage = TestHelper.CreateTestStorage(8)
			TestHelper.SpawnEntity(Storage, CFrame.new(0, 0, -4), Vector3.new(20, 20, 1), VerticeFile.ShapeToId.Cube, Color3.new(1, 1, 1), StudsId)
			const Cam = buildCamera(64, 64)
			const Scratch, Out = createStageIO(64, 64)
			const UCount, TCount = RenderEntityStageHelper.StageEntitiesDual(Storage, Cam, Scratch, Out, 1)
			expect(UCount).to.equal(0)
			expect(TCount > 0).to.equal(true)

			buffer.fill(TileBinningHelper.TileHead, 0, 0xFF, 4 * 4)
			const BinCursor = TileBinningHelper.BinTexturedReverse(Out.TexTris, TCount * 64, 64, 64, 2, 2, 0, 63, 64, 0)
			expect(BinCursor > 0).to.equal(true)
			const FirstEntry = buffer.readi32(TileBinningHelper.TileHead, 4)
			const BandDirect = buffer.create(64 * 64 * 4)
			const HasDrawn, DirectWritten = TileEntryEvalHelper.RasterizeTileChain(
				FirstEntry, 32, 0, 32, 32, BandDirect, 0, 64 * 4, false,
				Out.UntexTris, Out.TexTris, TextureTable.GetAllCachedBuffers(), 64, 64, 63, 63,
				buffer.create(32 * 32 * 4), buffer.create(32 * 32 * 4)
			)
			expect(HasDrawn or DirectWritten).to.equal(true)
			expect(DirectWritten).to.equal(true)

			const BandWithZ = buffer.create(64 * 64 * 4)
			TileRasterizerMath.RasterizeBandDual({
				UntexBuf = Out.UntexTris, UntexBytes = 0, TexBuf = Out.TexTris, TexBytes = TCount * 64,
				TextureBuffers = TextureTable.GetAllCachedBuffers(), TextureWidth = 64, TextureHeight = 64,
				ActiveWidth = 64, ActiveHeight = 64, BandPixelBuf = BandWithZ, BandZBuf = buffer.create(64 * 64 * 4),
				BandStartY = 0, BandEndY = 63,
			})
			expect(buffer.readu32(BandDirect, (16 * 64 + 48) * 4)).to.equal(buffer.readu32(BandWithZ, (16 * 64 + 48) * 4))

			Shadows.Clear()
			const ShadowStore = TestHelper.CreateTestStorage(4)
			const CasterId = TestHelper.SpawnEntity(ShadowStore, CFrame.new(0, 2, -10), Vector3.new(2, 4, 2))
			const ShadowBvh = EntityBvh.new(4)
			EntityBvh.Update(ShadowBvh, ShadowStore, 1)
			Shadows.Precompute(ShadowBvh, ShadowStore, 1)
			expect(Shadows.Rebuild(ShadowBvh, ShadowStore, nil, 1)).to.equal(0)
			ComponentLibrary.AddPositionComponent(Vector3.new(1, 2, -10), CasterId, ShadowStore)
			expect(Shadows.Rebuild(ShadowBvh, ShadowStore, nil, 1)).to.equal(1)
			Shadows.Clear()
		end)
	end)
end
