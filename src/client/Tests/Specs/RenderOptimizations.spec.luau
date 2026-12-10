--!strict
--!optimize 2

--[=[
	@class RenderOptimizationsSpec
	TestEZ specification verifying parallel worker scattering, BVH dirty tracking,
	single-pass culling/staging, rasterizer tile binning, shadow anti-blindspot fixes,
	and adaptive worker-entity budgeting.
]=]

-- Functions --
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
	const Players = game:GetService("Players") :: Players
	const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

	-- Static References --
	const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
	const ConfigsFolder = SharedFolder:WaitForChild("Configs")
	const SystemsFolder = SharedFolder:WaitForChild("Systems")
	const SharedRenderFolder = SystemsFolder:WaitForChild("Render")
	const SharedRenderCulling = SharedRenderFolder:WaitForChild("Culling")
	const SharedRenderVertice = SharedRenderFolder:WaitForChild("Geometry"):WaitForChild("Vertice")
	const ClientFolder = (Players.LocalPlayer :: Player):WaitForChild("PlayerScripts"):WaitForChild("Client")
	const RenderFolder = ClientFolder:WaitForChild("Systems"):WaitForChild("Render")
	const RenderGeometry = RenderFolder:WaitForChild("Geometry")
	const RenderRasterizer = RenderFolder:WaitForChild("Rasterizer")

	-- Libraries --
	const RenderConfig = require(ConfigsFolder:WaitForChild("RenderConfig"))
	const ComponentLibrary = require(SystemsFolder:WaitForChild("Ecs"):WaitForChild("ComponentLibrary"))
	const VerticeFile = require(SharedRenderVertice:WaitForChild("VerticeFile"))
	const RenderMath = require(RenderGeometry:WaitForChild("RenderMath"))
	const RenderEmitHelper = require(RenderGeometry:WaitForChild("RenderStage"):WaitForChild("RenderEmitHelper"))
	const RenderEntityStageHelper =
		require(RenderGeometry:WaitForChild("RenderStage"):WaitForChild("RenderEntityStageHelper"))
	const EntityBvh = require(SharedRenderCulling:WaitForChild("EntityBvh"))
	const ViewCulling = require(SharedRenderCulling:WaitForChild("ViewCulling"))
	const WorkerScatterHelper = require(RenderRasterizer:WaitForChild("WorkerScatterHelper"))
	const WorkerPartitionHelper = require(RenderRasterizer:WaitForChild("WorkerPartitionHelper"))
	const TileRasterizerMath = require(RenderRasterizer:WaitForChild("TileRasterizerMath"))
	const TileEntryEvalHelper = require(RenderRasterizer:WaitForChild("TileEntryEvalHelper"))
	const TileBinningHelper = require(RenderRasterizer:WaitForChild("TileBinningHelper"))
	const TileTextureCache = require(RenderRasterizer:WaitForChild("TileTextureCache"))
	const TextureTable = require(SharedRenderFolder:WaitForChild("Texture"):WaitForChild("TextureTable"))
	const TextureTableHelper = require(SharedRenderFolder:WaitForChild("Texture"):WaitForChild("TextureTableHelper"))
	const QuadRendererHelper = require(RenderFolder:WaitForChild("QuadRenderer"):WaitForChild("QuadRendererHelper"))
	const Shadows = require(RenderFolder:WaitForChild("Shadows"))
	const ShadowsHullHelper = require(RenderFolder:WaitForChild("Shadows"):WaitForChild("ShadowsHullHelper"))
	const ShadowsPrecomputeHelper = require(RenderFolder:WaitForChild("Shadows"):WaitForChild("ShadowsPrecomputeHelper"))
	const ShadowsMath = require(RenderFolder:WaitForChild("Shadows"):WaitForChild("ShadowsMath"))
	const ParallelWorkerHelper = require(RenderFolder:WaitForChild("Worker"):WaitForChild("ParallelWorkerHelper"))
	const Rasterizer = require(RenderRasterizer)
	const TestHelper = require(script.Parent.Parent:WaitForChild("TestHelper"))

	-- Local Functions --
	local function BuildCamera(Width: number, Height: number): RenderEntityStageHelper.CameraFrame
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

	local function CreateStageIO(Height: number, MaxTris: number)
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

	-- Functions --
	describe("WorkerScatterHelper & WorkerPartitionHelper Optimizations", function()
		it("preserves triangles assigned to worker 16 without 4-bit nibble overflow", function()
			const UntexTris: buffer, UntexBounds: buffer = buffer.create(32), buffer.create(4)
			buffer.writeu16(UntexBounds, 0, 60)
			buffer.writeu16(UntexBounds, 2, 63)
			buffer.writeu32(UntexTris, 24, 0xFF112233)
			const RowToWorker = buffer.create(64)
			buffer.fill(RowToWorker, 0, 16, 64)
			const OutUSlices: { buffer }, OutTSlices: { buffer } = {}, {}
			const OutUBytes: { number }, OutTBytes: { number } = table.create(16, 0), table.create(16, 0)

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
			for i = 1, 6 do
				Sum += Counts[i]
			end
			expect(Sum).to.equal(600)
			expect(Counts[1] < Counts[6]).to.equal(true)

			const State = ParallelWorkerHelper.CreateState()
			const DiffBytes = ParallelWorkerHelper.PrepareStageInput(
				State, buffer.create(12), buffer.create(12), buffer.create(36), buffer.create(4), buffer.create(4), 1, 64
			)
			buffer.writei32(State.StageRowWorkDiff, 20 * 4, 50)
			buffer.writei32(State.StageRowWorkDiff, 30 * 4, -50)
			const PackFn = ParallelWorkerHelper.PackStageOutput :: any
			const _: any, _: any, _: any, _: any, _: any, MinRow: number, MaxRow: number =
				PackFn(State, 0, 0, DiffBytes)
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

			const Cam = BuildCamera(128, 128)
			const RawVis = EntityBvh.Cull(CullTree, Cam)
			expect(RawVis).to.equal(2)

			const ViewAny = ViewCulling :: { [string]: any }
			expect(type(ViewAny.PrepareFrontToBack)).to.equal("function")
			const SortedIds: buffer, FilteredCount: number, SubScratch: buffer =
				ViewAny.PrepareFrontToBack(CullTree, Storage, RawVis, Cam)
			const Packed: { any }, PackedCount: number = ViewCulling.PackFrontToBack(CullTree, Storage, RawVis, Cam)
			expect(FilteredCount).to.equal(PackedCount)

			const ScratchA: RenderEntityStageHelper.StageScratch, OutA: RenderEntityStageHelper.StageOutput =
				CreateStageIO(128, 256)
			const ScratchB: RenderEntityStageHelper.StageScratch, OutB: RenderEntityStageHelper.StageOutput =
				CreateStageIO(128, 256)
			const UA: number, TA: number = RenderEntityStageHelper.StageEntitiesDual(Packed :: any, Cam, ScratchA, OutA, PackedCount)
			const StageAny = RenderEntityStageHelper :: { [string]: any }
			expect(type(StageAny.StageIndexedEntities)).to.equal("function")
			const UB: number, TB: number = StageAny.StageIndexedEntities(Storage, SortedIds, FilteredCount, SubScratch, Cam, ScratchB, OutB)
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
			const TexA: buffer, TexB: buffer, TexC: buffer =
				buffer.create(64 * 64 * 4), buffer.create(64 * 64 * 4), buffer.create(64 * 64 * 4)
			buffer.writeu32(TexA, 0, 0xFF102030)
			buffer.writeu32(TexB, 0, 0xFF55AA11)
			buffer.writeu32(TexC, 0, 0xFFEE9922)
			TileTextureCache.GetShadedTexture(TexA, 0xFFCCCCCC, 64, 64)
			TileTextureCache.GetShadedTexture(TexB, 0xFFCCCCCC, 64, 64)
			TileTextureCache.GetShadedTexture(TexC, 0xFFCCCCCC, 64, 64)
			expect(TileTextureCache.FindCached(TexA, 0x00CCCCCC, 64 * 64 * 4) ~= nil).to.equal(true)

			const Storage = TestHelper.CreateTestStorage(8)
			TestHelper.SpawnEntity(Storage, CFrame.new(0, 0, -4), Vector3.new(20, 20, 1), VerticeFile.ShapeToId.Cube, Color3.new(1, 1, 1), StudsId)
			const Cam = BuildCamera(64, 64)
			const Scratch: RenderEntityStageHelper.StageScratch, Out: RenderEntityStageHelper.StageOutput =
				CreateStageIO(64, 64)
			const UCount: number, TCount: number = RenderEntityStageHelper.StageEntitiesDual(Storage, Cam, Scratch, Out, 1)
			expect(UCount).to.equal(0)
			expect(TCount > 0).to.equal(true)

			buffer.fill(TileBinningHelper.TileHead, 0, 0xFF, 4 * 4)
			const BinCursor = TileBinningHelper.BinTexturedReverse(Out.TexTris, TCount * 64, 64, 64, 2, 2, 0, 63, 64, 0)
			expect(BinCursor > 0).to.equal(true)
			const FirstEntry = buffer.readi32(TileBinningHelper.TileHead, 4)
			const BandDirect = buffer.create(64 * 32 * 4)
			const HasDrawn: boolean, DirectWritten: boolean = TileEntryEvalHelper.RasterizeTileChain(
				FirstEntry, 32, 0, 32, 32, BandDirect, 0, 64 * 4, false,
				Out.UntexTris, Out.TexTris, TextureTable.GetAllCachedBuffers(), 64, 64, 63, 63,
				buffer.create(32 * 16 * 4), buffer.create(32 * 16 * 4)
			)
			expect(HasDrawn or DirectWritten).to.equal(true)
			expect(DirectWritten).to.equal(true)

			const BandWithZ = buffer.create(64 * 32 * 4)
			TileRasterizerMath.RasterizeBandDual({
				UntexBuf = Out.UntexTris, UntexBytes = 0, TexBuf = Out.TexTris, TexBytes = TCount * 64,
				TextureBuffers = TextureTable.GetAllCachedBuffers(), TextureWidth = 64, TextureHeight = 64,
				ActiveWidth = 64, ActiveHeight = 64, BandPixelBuf = BandWithZ, BandZBuf = buffer.create(64 * 32 * 4),
				BandStartY = 0, BandEndY = 63,
			})
			expect(buffer.readu32(BandDirect, (8 * 64 + 48) * 4)).to.equal(buffer.readu32(BandWithZ, (8 * 64 + 48) * 4))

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

	describe("RasterInfoBuffer & Pre-Parallel WorkerItemOrganizer", function()
		it("records per-row raster work into RasterInfoBuffer and partitions bands from older frame data", function()
			const InfoModule = RenderRasterizer:FindFirstChild("RasterInfoBuffer") :: ModuleScript?
			const OrganizerModule = RenderRasterizer:FindFirstChild("WorkerItemOrganizer") :: ModuleScript?
			expect(InfoModule ~= nil).to.equal(true)
			expect(OrganizerModule ~= nil).to.equal(true)
			expect((Rasterizer :: any).InfoBuffer ~= nil).to.equal(true)
			if not InfoModule or not OrganizerModule then
				return
			end

			const RasterInfoBuffer = require(InfoModule)
			const WorkerItemOrganizer = require(OrganizerModule)

			const Width: number, Height: number = 128, 128
			const Storage = TestHelper.CreateTestStorage(8)
			TestHelper.SpawnEntity(Storage, CFrame.new(0, 4, -10), Vector3.new(3, 3, 2), VerticeFile.ShapeToId.Cube, Color3.fromRGB(220, 80, 60))
			TestHelper.SpawnEntity(Storage, CFrame.new(0, -4, -10), Vector3.new(3, 3, 2), VerticeFile.ShapeToId.Cube, Color3.fromRGB(60, 120, 220))
			const Cam = BuildCamera(Width, Height)
			const Scratch: RenderEntityStageHelper.StageScratch, Out: RenderEntityStageHelper.StageOutput =
				CreateStageIO(Height, 64)
			const UCount: number, TCount: number = RenderEntityStageHelper.StageEntitiesDual(Storage, Cam, Scratch, Out, 2)
			expect(UCount > 0).to.equal(true)

			const InfoState = RasterInfoBuffer.Create(Height)
			const TopBandInfo = buffer.create(64 * 4)
			const BotBandInfo = buffer.create(64 * 4)
			TileRasterizerMath.RasterizeBandDual({
				UntexBuf = Out.UntexTris, UntexBytes = UCount * 32, TexBuf = Out.TexTris, TexBytes = TCount * 64,
				TextureBuffers = TextureTable.GetAllCachedBuffers(), TextureWidth = 64, TextureHeight = 64,
				ActiveWidth = Width, ActiveHeight = Height,
				BandPixelBuf = buffer.create(Width * 32 * 4), BandZBuf = nil,
				BandStartY = 0, BandEndY = 63, BandInfoBuf = TopBandInfo,
			})
			TileRasterizerMath.RasterizeBandDual({
				UntexBuf = Out.UntexTris, UntexBytes = UCount * 32, TexBuf = Out.TexTris, TexBytes = TCount * 64,
				TextureBuffers = TextureTable.GetAllCachedBuffers(), TextureWidth = 64, TextureHeight = 64,
				ActiveWidth = Width, ActiveHeight = Height,
				BandPixelBuf = buffer.create(Width * 32 * 4), BandZBuf = nil,
				BandStartY = 64, BandEndY = 127, BandInfoBuf = BotBandInfo,
			})

			RasterInfoBuffer.ApplyBandSlice(InfoState, 0, 63, TopBandInfo, 1)
			RasterInfoBuffer.ApplyBandSlice(InfoState, 64, 127, BotBandInfo, 1)
			expect(InfoState.HasHistory).to.equal(true)

			local TotalTopWork: number, TotalBotWork: number = 0, 0
			for RowY = 0, 63 do
				TotalTopWork += RasterInfoBuffer.GetRowWork(InfoState, RowY)
			end
			for RowY = 64, 127 do
				TotalBotWork += RasterInfoBuffer.GetRowWork(InfoState, RowY)
			end
			expect(TotalTopWork > 0).to.equal(true)
			expect(TotalBotWork > 0).to.equal(true)

			const RowToWorker = buffer.create(Height)
			const BandStarts: { number }, BandEnds: { number } = table.create(2, 0), table.create(2, 0)
			WorkerItemOrganizer.PartitionBandsFromInfo(
				InfoState, buffer.create(Height * 4), RowToWorker, buffer.create((Height + 1) * 4),
				Height, 2, BandStarts, BandEnds, nil
			)
			expect(BandStarts[1]).to.equal(0)
			expect(BandEnds[2]).to.equal(Height - 1)
			expect(BandStarts[2]).to.equal(BandEnds[1] + 1)
		end)

		it("organizes visible items into overlapping worker Y-bands before parallel dispatch preserving front-to-back order", function()
			const OrganizerModule = RenderRasterizer:FindFirstChild("WorkerItemOrganizer") :: ModuleScript?
			expect(OrganizerModule ~= nil).to.equal(true)
			if not OrganizerModule then
				return
			end
			const WorkerItemOrganizer = require(OrganizerModule)

			const Width: number, Height: number = 128, 128
			const Cam = BuildCamera(Width, Height)
			const Storage = TestHelper.CreateTestStorage(8)
			const TopId = TestHelper.SpawnEntity(Storage, CFrame.new(0, 5, -10), Vector3.new(2, 2, 2), VerticeFile.ShapeToId.Cube, Color3.fromRGB(255, 50, 50))
			const BotId = TestHelper.SpawnEntity(Storage, CFrame.new(0, -5, -10), Vector3.new(2, 2, 2), VerticeFile.ShapeToId.Cube, Color3.fromRGB(50, 50, 255))
			const SpanId = TestHelper.SpawnEntity(Storage, CFrame.new(0, 0, -12), Vector3.new(2, 12, 2), VerticeFile.ShapeToId.Cube, Color3.fromRGB(50, 255, 50))
			expect(TopId == 1 and BotId == 2 and SpanId == 3).to.equal(true)

			const RowToWorker = buffer.create(Height)
			buffer.fill(RowToWorker, 0, 1, 64)
			buffer.fill(RowToWorker, 64, 2, 64)

			const OutCounts = table.create(2, 0) :: { number }
			const OutPos: { buffer }, OutSize: { buffer }, OutDir: { buffer }, OutVis: { buffer }, OutProp: { buffer } =
				{}, {}, {}, {}, {}
			const OutCap = table.create(2, 0) :: { number }

			WorkerItemOrganizer.OrganizeItems(
				2, Storage, 3, nil, nil, Cam, RowToWorker, Height,
				OutCounts, OutCap, OutPos, OutSize, OutDir, OutVis, OutProp
			)

			expect(OutCounts[1]).to.equal(2)
			expect(OutCounts[2]).to.equal(2)
			expect(math.abs(buffer.readf32(OutPos[1], 4) - 5) < 1e-4).to.equal(true)
			expect(math.abs(buffer.readf32(OutPos[1], 16) - 0) < 1e-4).to.equal(true)
			expect(math.abs(buffer.readf32(OutPos[2], 4) - (-5)) < 1e-4).to.equal(true)
			expect(math.abs(buffer.readf32(OutPos[2], 16) - 0) < 1e-4).to.equal(true)

			const WorkerState = ParallelWorkerHelper.CreateState()
			const DiffBytes = ParallelWorkerHelper.PrepareStageInput(
				WorkerState, OutPos[1], OutSize[1], OutDir[1], OutVis[1], OutProp[1], OutCounts[1], Height
			)
			expect(DiffBytes).to.equal((Height + 1) * 4)
			const UntexCount: number, TexCount: number = RenderEntityStageHelper.StageEntitySlice(
				WorkerState.SliceCtx, Cam, WorkerState.ScratchCtx, WorkerState.StageOutCtx
			)
			expect(UntexCount > 0 and TexCount == 0).to.equal(true)

			const ShadowTri = buffer.create(32)
			buffer.writeu32(ShadowTri, 24, 0xFF010203)
			const MergedBuf: buffer, MergedBytes: number =
				ParallelWorkerHelper.MergeShadowSlice(WorkerState, UntexCount, ShadowTri, 32)
			expect(MergedBytes).to.equal(UntexCount * 32 + 32)
			expect(buffer.readu32(MergedBuf, UntexCount * 32 + 24)).to.equal(0xFF010203)

			const BandInfoA = ParallelWorkerHelper.AcquireBandInfoBuffer(WorkerState, 64)
			const BandInfoB = ParallelWorkerHelper.AcquireBandInfoBuffer(WorkerState, 64)
			expect(BandInfoA).to.equal(BandInfoB)
			expect(buffer.len(BandInfoA) >= 64 * 4).to.equal(true)
		end)
	end)

	describe("Shadow Blindspot Fixes & Performance Optimizations", function()
		it("aligns cyclically shifted BinA/BinB polygons without bowtie inversion", function()
			const Entry = ShadowsPrecomputeHelper.NewEntry()
			const Slot = Entry.Slots[1]
			const PtsA: buffer, PtsB: buffer = Slot.BinPts[1], Slot.BinPts[2]
			-- Same 4x4 square in CW (X, Z) order, shifted by 1 index in BinB
			const Verts = { { 0, 0 }, { 0, 4 }, { 4, 4 }, { 4, 0 } }
			for i = 1, 4 do
				buffer.writef32(PtsA, (i - 1) * 8, Verts[i][1])
				buffer.writef32(PtsA, (i - 1) * 8 + 4, Verts[i][2])
				const Shifted = Verts[(i % 4) + 1]
				buffer.writef32(PtsB, (i - 1) * 8, Shifted[1])
				buffer.writef32(PtsB, (i - 1) * 8 + 4, Shifted[2])
			end
			Slot.BinCounts[1], Slot.BinCounts[2] = 4, 4

			const InterpBuf: buffer, InterpCount: number = ShadowsPrecomputeHelper.ResolveSlotPolygon(Slot, 1, 2, 0.5)
			expect(InterpCount).to.equal(4)
			-- Signed area of the 4x4 square must remain ~16 (a shifted bowtie collapses to ~0)
			local SignedArea2 = 0
			for i = 0, InterpCount - 1 do
				const j = (i + 1) % InterpCount
				const X0: number, Z0: number = buffer.readf32(InterpBuf, i * 8), buffer.readf32(InterpBuf, i * 8 + 4)
				const X1: number, Z1: number = buffer.readf32(InterpBuf, j * 8), buffer.readf32(InterpBuf, j * 8 + 4)
				SignedArea2 += X0 * Z1 - X1 * Z0
			end
			expect(math.abs(SignedArea2) * 0.5 > 12).to.equal(true)
		end)

		it("simplifies high-vertex sphere hulls and populates per-slot bounding spheres", function()
			const Entry = ShadowsPrecomputeHelper.NewEntry()
			const Slot = Entry.Slots[1]
			Slot.PlaneA, Slot.PlaneBX, Slot.PlaneBZ = 0, 0, 0
			Slot.RA, Slot.RB, Slot.ROff, Slot.HalfX = 1, 0, 0, 40
			Slot.FA, Slot.FB, Slot.FOff, Slot.HalfZ = 0, 1, 0, 40
			const SphereMesh = VerticeFile.GetShapeData(VerticeFile.ShapeToId.Sphere)
			const Ctx: ShadowsHullHelper.CasterContext = {
				X = 0, Y = 3, Z = -12, RX = 1, RY = 0, RZ = 0, UX = 0, UY = 1, UZ = 0, FX = 0, FY = 0, FZ = -1,
				HX = 2, HY = 2, HZ = 2, LightX = -0.4, LightY = 0.85, LightZ = -0.35,
				Verts = SphereMesh.LocalVertices, VertCount = SphereMesh.VertexCount,
			}
			ShadowsHullHelper.BuildSlotPolygon(Slot, Ctx)
			expect(Slot.Count >= 3 and Slot.Count <= 10).to.equal(true)
			expect(((Slot :: any).BoundRadius or 0) > 1).to.equal(true)
		end)

		it("eliminates ground Z-fighting blindspots and clipped-polygon cracks on grazing shadows", function()
			const Width: number, Height: number = 128, 128
			const Storage = TestHelper.CreateTestStorage(4)
			const GroundId = TestHelper.SpawnEntity(Storage, CFrame.new(0, -4, -18), Vector3.new(40, 1, 40), VerticeFile.ShapeToId.Cube, Color3.fromRGB(120, 200, 120))
			expect(GroundId).to.equal(1)

			const Cam = BuildCamera(Width, Height)
			const Scratch: RenderEntityStageHelper.StageScratch, Out: RenderEntityStageHelper.StageOutput =
				CreateStageIO(Height, 256)
			const GroundU: number, GroundT: number = RenderEntityStageHelper.StageEntitiesDual(Storage, Cam, Scratch, Out, 1)
			expect(GroundU > 0 and GroundT == 0).to.equal(true)

			-- Build a 6-vertex shadow polygon sitting directly on top of the ground (Y = -3.5) and straddling the near/left guard band
			const Entry = ShadowsPrecomputeHelper.NewEntry()
			const Slot = Entry.Slots[1]
			Slot.PlaneA, Slot.PlaneBX, Slot.PlaneBZ = -3.5, 0, 0
			Slot.ColR, Slot.ColG, Slot.ColB = 120, 200, 120
			const Poly = {
				{ -3, -24 }, { -4, -16 }, { -3, -10 }, { 3, -10 }, { 4, -16 }, { 3, -24 },
			}
			for i = 1, #Poly do
				buffer.writef32(Slot.Pts, (i - 1) * 8, Poly[i][1])
				buffer.writef32(Slot.Pts, (i - 1) * 8 + 4, Poly[i][2])
			end
			const SlotAny = Slot :: { [string]: any }
			SlotAny.BoundX, SlotAny.BoundY, SlotAny.BoundZ, SlotAny.BoundRadius = 0, -3.5, -17, 10

			const ShadowColor = 0xFF102010
			ShadowsMath.EmitShadowPolygon(Slot, Slot.Pts, #Poly, Cam, Scratch, Out, ShadowColor)
			expect(Out.UntexCount > GroundU).to.equal(true)

			-- Also emit a near-plane-straddling clipped 6-vertex shadow polygon (exercises single-pass clipping)
			const ClippedPoly = {
				{ -4, -12 }, { -5, -5 }, { -4, 1 }, { 4, 1 }, { 5, -5 }, { 4, -12 },
			}
			const ClipBuf = buffer.create(#ClippedPoly * 8)
			for i = 1, #ClippedPoly do
				buffer.writef32(ClipBuf, (i - 1) * 8, ClippedPoly[i][1])
				buffer.writef32(ClipBuf, (i - 1) * 8 + 4, ClippedPoly[i][2])
			end
			SlotAny.BoundX, SlotAny.BoundY, SlotAny.BoundZ, SlotAny.BoundRadius = 0, -3.5, -6, 12
			const BeforeClippedTris = Out.UntexCount
			ShadowsMath.EmitShadowPolygon(Slot, ClipBuf, #ClippedPoly, Cam, Scratch, Out, ShadowColor)
			expect(Out.UntexCount > BeforeClippedTris).to.equal(true)

			const PixelBuf = buffer.create(Width * (Height // 2) * 4)
			TileRasterizerMath.RasterizeBandDual({
				UntexBuf = Out.UntexTris, UntexBytes = Out.UntexCount * 32,
				TexBuf = Out.TexTris, TexBytes = 0,
				TextureBuffers = TextureTable.GetAllCachedBuffers(), TextureWidth = 64, TextureHeight = 64,
				ActiveWidth = Width, ActiveHeight = Height,
				BandPixelBuf = PixelBuf, BandZBuf = nil, BandStartY = 0, BandEndY = Height - 1,
			})

			-- Sample interior odd rows of the shadow on screen (world X=0, Y=-3.5, Z=-17 -> ScreenY ~= 64 + 3.5*Focal/17)
			const SampleOddY = bit32.bor(math.floor(64 + (3.5 * Cam.FocalLength) / 17), 1)
			local ShadowHits: number, GroundBleeds: number = 0, 0
			for Dy = -6, 6, 2 do
				const PackedY = bit32.rshift(SampleOddY + Dy, 1)
				for Dx = -6, 6 do
					const Pix = buffer.readu32(PixelBuf, (PackedY * Width + (64 + Dx)) * 4)
					if Pix == ShadowColor then
						ShadowHits += 1
					elseif Pix ~= 0 then
						GroundBleeds += 1
					end
				end
			end
			expect(ShadowHits > 50).to.equal(true)
			expect(GroundBleeds).to.equal(0)
		end)

		it("respects MaxRecomputePerFrame budget for newly visible casters in Shadows.Stage", function()
			Shadows.Clear()
			const PrevBudget: number, PrevInterval: number = Shadows.GetQualityBudget()
			Shadows.SetQualityBudget(2, 1)

			const Storage = TestHelper.CreateTestStorage(16)
			TestHelper.SpawnEntity(Storage, CFrame.new(0, -4, -18), Vector3.new(60, 2, 60))
			for i = 1, 8 do
				TestHelper.SpawnEntity(Storage, CFrame.new((i - 4.5) * 4, -1, -18), Vector3.new(2, 4, 2))
			end
			const BvhObj = EntityBvh.new(16)
			EntityBvh.Update(BvhObj, Storage, 9)
			const Cam = BuildCamera(128, 128)
			const RawVis = EntityBvh.Cull(BvhObj, Cam)

			const Scratch1: RenderEntityStageHelper.StageScratch, Out1: RenderEntityStageHelper.StageOutput =
				CreateStageIO(128, 256)
			Shadows.Stage(BvhObj, Storage, RawVis, Cam, Scratch1, Out1)
			const FirstFrameTris = Out1.UntexCount

			const Scratch2: RenderEntityStageHelper.StageScratch, Out2: RenderEntityStageHelper.StageOutput =
				CreateStageIO(128, 256)
			Shadows.Stage(BvhObj, Storage, RawVis, Cam, Scratch2, Out2)
			const SecondFrameTris = Out2.UntexCount

			expect(FirstFrameTris > 0).to.equal(true)
			expect(SecondFrameTris > FirstFrameTris).to.equal(true)

			Shadows.SetQualityBudget(PrevBudget, PrevInterval)
			Shadows.Clear()
		end)

		it("enforces WorkerEntities MaxEntitiesPerWorker, StageFarClip, and PackCameraFrame round-trip", function()
			const WorkerItemOrganizer = require(RenderRasterizer:WaitForChild("WorkerItemOrganizer"))
			const Width, Height = 128, 128
			const Cam: any = BuildCamera(Width, Height)
			Cam.MaxEntitiesPerWorker = 2
			Cam.SubPixelCull = 1.25
			Cam.StageFarClip = 40

			const PackedBuf = buffer.create(120 + RenderConfig.MaxWorkerSlots * 4)
			const Weights = { 0.5, 0.5 }
			RenderMath.PackCameraFrame(PackedBuf, Cam, 14, Weights, 2)
			const UnpackedCam: any = {}
			const OutWeights = { 0, 0 }
			RenderMath.UnpackCameraFrame(PackedBuf, UnpackedCam, OutWeights, 2)
			expect(math.abs(UnpackedCam.SubPixelCull - 1.25) < 1e-4).to.equal(true)
			expect(math.abs(UnpackedCam.StageFarClip - 40) < 1e-4).to.equal(true)
			expect(UnpackedCam.MaxEntitiesPerWorker).to.equal(2)
			expect(math.abs(OutWeights[1] - 0.5) < 1e-4).to.equal(true)

			const Storage = TestHelper.CreateTestStorage(8)
			-- 3 near entities in front + 1 far entity beyond StageFarClip (40)
			TestHelper.SpawnEntity(Storage, CFrame.new(0, 0, -10), Vector3.new(2, 2, 2))
			TestHelper.SpawnEntity(Storage, CFrame.new(0, 0, -15), Vector3.new(2, 2, 2))
			TestHelper.SpawnEntity(Storage, CFrame.new(0, 0, -20), Vector3.new(2, 2, 2))
			TestHelper.SpawnEntity(Storage, CFrame.new(0, 0, -60), Vector3.new(2, 2, 2))

			const RowToWorker = buffer.create(Height)
			buffer.fill(RowToWorker, 0, 1, Height)
			const OutCounts = { 0 }
			const OutCaps = { 0 }
			const OutPos, OutSize, OutDir, OutVis, OutProp = {} :: { buffer }, {} :: { buffer }, {} :: { buffer }, {} :: { buffer }, {} :: { buffer }

			WorkerItemOrganizer.OrganizeItems(
				1, Storage, 4, nil, nil, Cam, RowToWorker, Height,
				OutCounts, OutCaps, OutPos, OutSize, OutDir, OutVis, OutProp
			)
			-- Capped at 2 closest front-to-back entities (Z=-10 and Z=-15)
			expect(OutCounts[1]).to.equal(2)
			expect(math.abs(buffer.readf32(OutPos[1], 8) - (-10)) < 1e-4).to.equal(true)
			expect(math.abs(buffer.readf32(OutPos[1], 20) - (-15)) < 1e-4).to.equal(true)

			-- Unlimited cap still skips entity beyond StageFarClip (Z=-60)
			Cam.MaxEntitiesPerWorker = 0
			WorkerItemOrganizer.OrganizeItems(
				1, Storage, 4, nil, nil, Cam, RowToWorker, Height,
				OutCounts, OutCaps, OutPos, OutSize, OutDir, OutVis, OutProp
			)
			expect(OutCounts[1]).to.equal(3)
		end)

		it("runs sharded Prep_Cull and Prep_Shadows across all worker actors and feeds merged last-frame data into Prep_OrganizeItems", function()
			const RendererCallbackHelper =
				require(RenderFolder:WaitForChild("Renderer"):WaitForChild("RendererCallbackHelper"))
			const WorkerItemOrganizer = require(RenderRasterizer:WaitForChild("WorkerItemOrganizer"))
			const WorkerPrepHelper = require(RenderFolder:WaitForChild("Worker"):WaitForChild("WorkerPrepHelper"))

			-- 1. Verify OrganizeItems safely skips deleted or out-of-range slots from last frame's SortedIds
			const StaleStorage = TestHelper.CreateTestStorage(4)
			const LiveId = TestHelper.SpawnEntity(StaleStorage, CFrame.new(0, 0, -10), Vector3.new(2, 2, 2))
			const DeletedId = TestHelper.SpawnEntity(StaleStorage, CFrame.new(2, 0, -10), Vector3.new(2, 2, 2))
			buffer.writeu32(StaleStorage.Settings, (DeletedId - 1) * 4, 0)
			const StaleIds = buffer.create(12)
			buffer.writeu32(StaleIds, 0, LiveId - 1)
			buffer.writeu32(StaleIds, 4, DeletedId - 1)
			buffer.writeu32(StaleIds, 8, 999)
			const EmptySubScratch = {
				SubPositions = buffer.create(0),
				SubSizes = buffer.create(0),
				SubParentIdxs = buffer.create(0),
			}
			const StaleCam = BuildCamera(64, 64)
			const StaleRows = buffer.create(64)
			buffer.fill(StaleRows, 0, 1, 64)
			const StaleCounts, StaleCaps = { 0 }, { 0 }
			const SPos, SSize, SDir, SVis, SProp = {} :: { buffer }, {} :: { buffer }, {} :: { buffer }, {} :: { buffer }, {} :: { buffer }
			WorkerItemOrganizer.OrganizeItems(
				1, StaleStorage, 3, StaleIds, EmptySubScratch, StaleCam, StaleRows, 64,
				StaleCounts, StaleCaps, SPos, SSize, SDir, SVis, SProp
			)
			expect(StaleCounts[1]).to.equal(1)

			-- 2. Verify EntityBvh.Cull sharding partitions visible entities cleanly across N actors with zero overlap
			Shadows.Clear()
			const Storage = TestHelper.CreateTestStorage(16)
			TestHelper.SpawnEntity(Storage, CFrame.new(0, -4, -14), Vector3.new(40, 2, 40))
			for i = 1, 6 do
				TestHelper.SpawnEntity(Storage, CFrame.new((i - 3.5) * 3, -1, -12 - i * 2), Vector3.new(2, 4, 2))
			end
			const Cam = BuildCamera(128, 128)
			const ShardBvh = EntityBvh.new(16)
			EntityBvh.Update(ShardBvh, Storage, 7)
			const FullVis = EntityBvh.Cull(ShardBvh, Cam)
			expect(FullVis).to.equal(7)

			const SeenShardIds: { [number]: boolean } = {}
			local SumSharded = 0
			for ShardIdx = 1, 3 do
				const ShardCount = EntityBvh.Cull(ShardBvh, Cam, ShardIdx, 3)
				SumSharded += ShardCount
				for K = 0, ShardCount - 1 do
					const Id = buffer.readu32(ShardBvh.Visible, K * 4)
					expect(SeenShardIds[Id]).to.equal(nil)
					SeenShardIds[Id] = true
				end
			end
			expect(SumSharded).to.equal(FullVis)

			-- 3. Verify all worker actors run sharded Prep_Cull + Prep_Shadows and feed PrepActor's next-frame Prep_OrganizeItems
			const PrepState = RendererCallbackHelper.CreatePrepState(false)
			RendererCallbackHelper.ApplyPrepScene(
				PrepState,
				Storage.Position, Storage.Size, Storage.Direction, Storage.Visual, Storage.Settings,
				Storage.VersionBuffer, 7, 1, 1
			)

			const WorkerStates = {
				WorkerPrepHelper.CreateWorkerPrepState(),
				WorkerPrepHelper.CreateWorkerPrepState(),
			}
			for w = 1, 2 do
				WorkerPrepHelper.ApplyWorkerScene(
					WorkerStates[w],
					Storage.Position, Storage.Size, Storage.Direction, Storage.Visual, Storage.Settings,
					Storage.VersionBuffer, 7, 1, 1
				)
			end

			local LastDispatchedItems = 0
			local LastDispatchedShadowBytes = 0
			const MockWorkers: { any } = {}
			for w = 1, 2 do
				MockWorkers[w] = {
					SendMessage = function(
						_self: any, Msg: string, _Pos: any, _Size: any, _Dir: any, _Vis: any, _Prop: any,
						ItemCount: number, _Cam: any, _FId: number, _SY: number, _EY: number,
						_W: number, _H: number, _WIdx: number, _SBuf: any, ShadowBytes: number
					)
						if Msg == "Stage And Rasterize" then
							LastDispatchedItems += ItemCount
							LastDispatchedShadowBytes += ShadowBytes
						end
					end,
				}
			end

			const CamBuf = buffer.create(120 + RenderConfig.MaxWorkerSlots * 4)
			RenderMath.PackCameraFrame(CamBuf, Cam, 14, { 0.5, 0.5 }, 2)
			const EmptySprites = buffer.create(0)

			-- Frame 1 (cold start before worker chunks arrive): dispatches entities + shadows
			RendererCallbackHelper.RunPrepFrame(PrepState, MockWorkers :: any, 1, CamBuf, EmptySprites, 0, false)
			expect(LastDispatchedItems > 0).to.equal(true)
			expect(LastDispatchedShadowBytes > 0).to.equal(true)

			-- Both worker actors execute sharded Prep_Cull + Prep_Shadows in parallel and return chunks to PrepActor
			local TotalWorkerCulled = 0
			local TotalWorkerShadows = 0
			const DummyBandInfo = buffer.create(64 * 4)
			for w = 1, 2 do
				const IdsSlice, DepthsSlice, CullCount, SubPos, SubSize, SubParents, SubCount, ShadowTris, ShadowBounds, ShadowCount, Epoch =
					WorkerPrepHelper.RunShardedPrep(WorkerStates[w], w, 2, Cam, 14)
				TotalWorkerCulled += CullCount
				TotalWorkerShadows += ShadowCount
				RendererCallbackHelper.RunPrepWorkerChunk(
					PrepState, 1, w, (w - 1) * 64, w * 64 - 1, DummyBandInfo,
					IdsSlice, DepthsSlice, CullCount, SubPos, SubSize, SubParents, SubCount,
					ShadowTris, ShadowBounds, ShadowCount, 128, 128, Epoch
				)
			end
			expect(TotalWorkerCulled >= 7).to.equal(true)
			expect(TotalWorkerShadows > 0).to.equal(true)

			-- Frame 2: PrepActor merges returned worker chunks and feeds them into Prep_OrganizeItems (no single-actor cull/shadow rerun)
			LastDispatchedItems, LastDispatchedShadowBytes = 0, 0
			RendererCallbackHelper.RunPrepFrame(PrepState, MockWorkers :: any, 2, CamBuf, EmptySprites, 0, false)
			expect(PrepState.UsedWorkerPrepChunks).to.equal(true)
			expect(LastDispatchedItems > 0).to.equal(true)
			expect(LastDispatchedShadowBytes > 0).to.equal(true)

			Shadows.Clear()
		end)

		it("encodes 6-bit cube FaceMask and 1-bit ShadowToggle in Settings and skips disabled faces and shadows", function()
			const EcsModule = require(SystemsFolder:WaitForChild("Ecs"))
			const EcsBitfieldHelper = require(SystemsFolder:WaitForChild("Ecs"):WaitForChild("EcsBitfieldHelper"))
			const WorkerItemOrganizer = require(RenderRasterizer:WaitForChild("WorkerItemOrganizer"))

			const EcsAny = EcsModule :: { [string]: any }
			const CompAny = ComponentLibrary :: { [string]: any }
			const BitAny = EcsBitfieldHelper :: { [string]: any }
			expect(EcsAny.AllFacesMask).to.equal(0x3F)
			expect(EcsAny.CastShadowMask ~= nil).to.equal(true)
			expect(type(CompAny.SetFaceMask)).to.equal("function")
			expect(type(CompAny.GetFaceMask)).to.equal("function")
			expect(type(CompAny.SetCastShadow)).to.equal("function")
			expect(type(CompAny.GetCastShadow)).to.equal("function")
			expect(type(BitAny.ResolvePartFaceMask)).to.equal("function")
			expect(type(BitAny.ResolvePartCastShadow)).to.equal("function")

			const Storage = TestHelper.CreateTestStorage(8)
			-- Ground + angled cube at (4, -4, -14) so Top (+Y), Left (-X), and Front (+Z) are all camera-facing from origin
			const GroundId = TestHelper.SpawnEntity(Storage, CFrame.new(0, -6, -14), Vector3.new(40, 2, 40))
			const CubeId = TestHelper.SpawnEntity(Storage, CFrame.new(4, -3, -14), Vector3.new(2, 4, 2))
			expect(CompAny.GetFaceMask(CubeId, Storage)).to.equal(0x3F)
			expect(CompAny.GetCastShadow(CubeId, Storage)).to.equal(true)

			-- Full 6-face cube emits 3 visible faces = 6 triangles
			const Cam = BuildCamera(128, 128)
			const ScratchFull, OutFull = CreateStageIO(128, 64)
			const FullU, _ = RenderEntityStageHelper.StageEntitiesDual(Storage, Cam, ScratchFull, OutFull, 2)
			const ScratchSingle, OutSingle = CreateStageIO(128, 64)
			-- Restrict CubeId to Top (+Y) face only (0x04)
			CompAny.SetFaceMask(EcsAny.FaceTopMask, CubeId, Storage)
			expect(CompAny.GetFaceMask(CubeId, Storage)).to.equal(EcsAny.FaceTopMask)
			const TopOnlyU, _ = RenderEntityStageHelper.StageEntitiesDual(Storage, Cam, ScratchSingle, OutSingle, 2)
			expect(TopOnlyU < FullU).to.equal(true)

			-- Mask = 0 skips the cube completely in both staging and WorkerItemOrganizer
			CompAny.SetFaceMask(0, CubeId, Storage)
			const RowToWorker = buffer.create(128)
			buffer.fill(RowToWorker, 0, 1, 128)
			const Counts, Caps = { 0 }, { 0 }
			const P, S, D, V, Pr = {} :: { buffer }, {} :: { buffer }, {} :: { buffer }, {} :: { buffer }, {} :: { buffer }
			WorkerItemOrganizer.OrganizeItems(1, Storage, 2, nil, nil, Cam, RowToWorker, 128, Counts, Caps, P, S, D, V, Pr)
			expect(Counts[1]).to.equal(1)

			-- ShadowToggle = false skips CubeId in ShadowsMath.CollectVisibleCasters and PopulateCasterContext
			CompAny.SetFaceMask(0x3F, CubeId, Storage)
			CompAny.SetCastShadow(false, CubeId, Storage)
			expect(CompAny.GetCastShadow(CubeId, Storage)).to.equal(false)
			expect(CompAny.GetFaceMask(CubeId, Storage)).to.equal(0x3F)

			const BvhObj = EntityBvh.new(8)
			EntityBvh.Update(BvhObj, Storage, 2)
			const RawVis = EntityBvh.Cull(BvhObj, Cam)
			const Casters = table.create(8, 0)
			const CasterCount = ShadowsMath.CollectVisibleCasters(BvhObj, Storage, RawVis, Cam.Pos, Casters, 8)
			for i = 1, CasterCount do
				expect(Casters[i]).never.to.equal(CubeId - 1)
			end
			const Ctx: ShadowsHullHelper.CasterContext = {
				X = 0, Y = 0, Z = 0, RX = 1, RY = 0, RZ = 0, UX = 0, UY = 1, UZ = 0, FX = 0, FY = 0, FZ = 1,
				HX = 0, HY = 0, HZ = 0, LightX = 0, LightY = 1, LightZ = 0,
				Verts = VerticeFile.ShapeData[0].LocalVertices, VertCount = VerticeFile.ShapeData[0].VertexCount,
			}
			expect(ShadowsMath.PopulateCasterContext(Ctx, Storage, CubeId - 1)).to.equal(false)

			-- Verify BasePart attribute parsing for VisibleFaces / FaceMask / ShadowToggle
			const TestPart = Instance.new("Part")
			TestPart:SetAttribute("VisibleFaces", "Top, Right")
			TestPart:SetAttribute("ShadowToggle", false)
			expect(BitAny.ResolvePartFaceMask(TestPart)).to.equal(bit32.bor(EcsAny.FaceTopMask, EcsAny.FaceRightMask))
			expect(BitAny.ResolvePartCastShadow(TestPart)).to.equal(false)
			TestPart:Destroy()
			expect(GroundId).to.equal(1)
		end)

		it("executes the 32B pure-AABB pipeline across BVH, Shadows, IPC Organizer, and Staging with zero Direction bytes", function()
			Shadows.Clear()
			const EcsModule = require(SystemsFolder:WaitForChild("Ecs"))
			const ShadowsRayHelper = require(RenderFolder:WaitForChild("Shadows"):WaitForChild("ShadowsRayHelper"))
			const WorkerItemOrganizer = require(RenderRasterizer:WaitForChild("WorkerItemOrganizer"))
			const RenderAabbStageModule =
				RenderGeometry:WaitForChild("RenderStage"):FindFirstChild("RenderAabbStageHelper") :: ModuleScript?

			const EcsAny = EcsModule :: { [string]: any }
			const CompAny = ComponentLibrary :: { [string]: any }
			expect(EcsAny.IsAabbMask).to.equal(0x40)
			expect(EcsAny.MaxShapeId).to.equal(7)
			expect(type(CompAny.IsAabb)).to.equal("function")
			expect(RenderAabbStageModule ~= nil).to.equal(true)

			-- 1. Pure (0, 0, 0) AABB scene with a 0-byte Direction buffer proves zero Direction reads
			const PureStorage = TestHelper.CreateTestStorage(8)
			const GroundId = TestHelper.SpawnEntity(
				PureStorage, CFrame.new(0, -5, -14), Vector3.new(80, 2, 80), VerticeFile.ShapeToId.Cube, Color3.fromRGB(110, 180, 110)
			)
			const CasterId = TestHelper.SpawnEntity(
				PureStorage, CFrame.new(0, -2, -14), Vector3.new(2, 4, 2), VerticeFile.ShapeToId.Cube, Color3.fromRGB(220, 90, 60)
			)
			const SphereId = TestHelper.SpawnEntity(
				PureStorage, CFrame.new(4, -2, -16), Vector3.new(3, 3, 3), VerticeFile.ShapeToId.Sphere, Color3.fromRGB(90, 140, 230)
			)
			expect(CompAny.IsAabb(GroundId, PureStorage)).to.equal(true)
			expect(CompAny.IsAabb(CasterId, PureStorage)).to.equal(true)
			expect(CompAny.IsAabb(SphereId, PureStorage)).to.equal(true)

			const Cam = BuildCamera(128, 128)
			const RefScratch, RefOut = CreateStageIO(128, 256)
			const RefU, RefT = RenderEntityStageHelper.StageEntitiesDual(PureStorage, Cam, RefScratch, RefOut, 3)
			expect(RefU > 0 and RefT == 0).to.equal(true)

			-- Strip Direction to 0 bytes: BVH, Culling, Shadows, Organizer & Staging must not touch Direction
			PureStorage.Direction = buffer.create(0)

			const AabbBvh = EntityBvh.new(8)
			expect(EntityBvh.Update(AabbBvh, PureStorage, 3)).to.equal("Rebuilt")
			const RayT = EntityBvh.Raycast(
				AabbBvh, PureStorage, vector.create(0, 5, -14), vector.create(0, -1, 0), 20
			)
			expect(RayT ~= nil and math.abs((RayT :: number) - 5) < 1e-3).to.equal(true)

			const HitIdx: number, HitDist: number =
				ShadowsRayHelper.FindGround(AabbBvh.Tree, PureStorage, 0, -3.8, -14, CasterId - 1)
			expect(HitIdx).to.equal(GroundId - 1)
			expect(math.abs(HitDist - 0.2) < 1e-3).to.equal(true)
			expect(ShadowsRayHelper.CanSeeSun(AabbBvh.Tree, PureStorage, CasterId - 1, 0, 0, -14, -0.4, 0.85, -0.35)).to.equal(true)

			const RawVis = EntityBvh.Cull(AabbBvh, Cam)
			expect(RawVis).to.equal(3)
			const SortedIds, FilteredCount, SubScratch = ViewCulling.PrepareFrontToBack(AabbBvh, PureStorage, RawVis, Cam)
			expect(FilteredCount >= 3).to.equal(true)

			const ShadowScratch, ShadowOut = CreateStageIO(128, 256)
			Shadows.Stage(AabbBvh, PureStorage, RawVis, Cam, ShadowScratch, ShadowOut, 14)
			expect(ShadowOut.UntexCount > 0).to.equal(true)

			const RowToWorker = buffer.create(128)
			buffer.fill(RowToWorker, 0, 1, 128)
			const OutCounts, OutCaps = { 0 }, { 0 }
			const OutPos, OutSize, OutDir, OutVis, OutProp =
				{} :: { buffer }, {} :: { buffer }, {} :: { buffer }, {} :: { buffer }, {} :: { buffer }
			WorkerItemOrganizer.OrganizeItems(
				1, PureStorage, 3, nil, nil, Cam, RowToWorker, 128,
				OutCounts, OutCaps, OutPos, OutSize, OutDir, OutVis, OutProp
			)
			expect(OutCounts[1]).to.equal(3)
			expect(buffer.len(OutDir[1])).to.equal(0)

			const WorkerState = ParallelWorkerHelper.CreateState()
			ParallelWorkerHelper.PrepareStageInput(
				WorkerState, OutPos[1], OutSize[1], OutDir[1], OutVis[1], OutProp[1], OutCounts[1], 128
			)
			const StageU, StageT = RenderEntityStageHelper.StageEntitySlice(
				WorkerState.SliceCtx, Cam, WorkerState.ScratchCtx, WorkerState.StageOutCtx
			)
			expect(StageU).to.equal(RefU)
			expect(StageT).to.equal(RefT)
			for ByteIdx = 0, RefU * 32 - 4, 4 do
				expect(buffer.readu32(WorkerState.StageOutCtx.UntexTris, ByteIdx)).to.equal(
					buffer.readu32(RefOut.UntexTris, ByteIdx)
				)
			end
			expect(SortedIds ~= nil and SubScratch ~= nil).to.equal(true)

			-- 2. Mixed AABB + Rotated OBB front-to-back order & compact sparse OutDir
			const MixedStorage = TestHelper.CreateTestStorage(8)
			const NearAabb = TestHelper.SpawnEntity(MixedStorage, CFrame.new(-3, 0, -8), Vector3.new(2, 2, 2))
			const MidRotCF = CFrame.new(0, 0, -12) * CFrame.Angles(0, math.rad(40), 0)
			const MidRot = TestHelper.SpawnEntity(MixedStorage, MidRotCF, Vector3.new(2, 3, 2))
			const FarAabb = TestHelper.SpawnEntity(MixedStorage, CFrame.new(3, 0, -16), Vector3.new(2, 2, 2))
			expect(CompAny.IsAabb(NearAabb, MixedStorage)).to.equal(true)
			expect(CompAny.IsAabb(MidRot, MixedStorage)).to.equal(false)
			expect(CompAny.IsAabb(FarAabb, MixedStorage)).to.equal(true)

			const MixRefScratch, MixRefOut = CreateStageIO(128, 128)
			const MixRefU, _ = RenderEntityStageHelper.StageEntitiesDual(MixedStorage, Cam, MixRefScratch, MixRefOut, 3)

			WorkerItemOrganizer.OrganizeItems(
				1, MixedStorage, 3, nil, nil, Cam, RowToWorker, 128,
				OutCounts, OutCaps, OutPos, OutSize, OutDir, OutVis, OutProp
			)
			expect(OutCounts[1]).to.equal(3)
			expect(math.abs(buffer.readf32(OutDir[1], 0) - MidRotCF.RightVector.X) < 1e-4).to.equal(true)

			ParallelWorkerHelper.PrepareStageInput(
				WorkerState, OutPos[1], OutSize[1], OutDir[1], OutVis[1], OutProp[1], OutCounts[1], 128
			)
			const MixWorkerU, _ = RenderEntityStageHelper.StageEntitySlice(
				WorkerState.SliceCtx, Cam, WorkerState.ScratchCtx, WorkerState.StageOutCtx
			)
			expect(MixWorkerU).to.equal(MixRefU)
			for ByteIdx = 0, MixRefU * 32 - 4, 4 do
				expect(buffer.readu32(WorkerState.StageOutCtx.UntexTris, ByteIdx)).to.equal(
					buffer.readu32(MixRefOut.UntexTris, ByteIdx)
				)
			end
			Shadows.Clear()
		end)

		it("packs tile bins into 64B cache-line chunks, 64B untextured setups, and preserves sprite/resample accuracy", function()
			const BinAny = TileBinningHelper :: any
			expect(BinAny.ChunkStride).to.equal(64)
			expect(BinAny.ChunkCapacity).to.equal(14)
			expect(BinAny.SetupUntexStride).to.equal(64)

			-- Stage 20 stacked front-to-back triangles inside a single 64x64 viewport (> 14 chunk capacity)
			const UntexBuf = buffer.create(20 * 32)
			for Idx = 0, 19 do
				const Off = Idx * 32
				const InvZ = 0.5 - Idx * 0.01
				const Color = bit32.bor(0xFF000000, (255 - Idx * 10))
				buffer.writei16(UntexBuf, Off, 0)
				buffer.writei16(UntexBuf, Off + 2, 0)
				buffer.writef32(UntexBuf, Off + 4, InvZ / (63 * 63))
				buffer.writei16(UntexBuf, Off + 8, 0)
				buffer.writei16(UntexBuf, Off + 10, 63)
				buffer.writef32(UntexBuf, Off + 12, InvZ / (63 * 63))
				buffer.writei16(UntexBuf, Off + 16, 63)
				buffer.writei16(UntexBuf, Off + 18, 0)
				buffer.writef32(UntexBuf, Off + 20, InvZ / (63 * 63))
				buffer.writeu32(UntexBuf, Off + 24, Color)
			end
			const PixBuf = buffer.create(64 * 32 * 4)
			const ZBuf = buffer.create(64 * 32 * 4)
			TileRasterizerMath.RasterizeBandDual({
				UntexBuf = UntexBuf, UntexBytes = 20 * 32, TexBuf = buffer.create(0), TexBytes = 0,
				TextureBuffers = TextureTable.GetAllCachedBuffers(), TextureWidth = 64, TextureHeight = 64,
				ActiveWidth = 64, ActiveHeight = 64, BandPixelBuf = PixBuf, BandZBuf = ZBuf,
				BandStartY = 0, BandEndY = 63,
			})
			expect(buffer.readu32(PixBuf, (4 * 64 + 8) * 4)).to.equal(0xFF0000FF)

			-- QuadRenderer sprite Z-rejection and visible tinting
			const SpriteTex = buffer.create(4 * 4 * 4)
			buffer.fill(SpriteTex, 0, 0xFF, 4 * 4 * 4)
			const SpriteBuf = buffer.create(2 * 48)
			-- Sprite 0: behind existing Z (should be rejected)
			QuadRendererHelper.WriteSpriteRecord(SpriteBuf, 0, 0.05, 4, 15, 4, 15, 4, 4, 1 / 12, 1 / 12, 1, 128, false, 1, 0, 0)
			-- Sprite 1: in front of existing Z (should draw red-tinted)
			QuadRendererHelper.WriteSpriteRecord(SpriteBuf, 1, 0.9, 40, 51, 40, 51, 40, 40, 1 / 12, 1 / 12, 1, 128, false, 1, 0, 0)
			QuadRendererHelper.RasterizeSpriteBand(PixBuf, ZBuf, 64, 0, 63, SpriteBuf, 2, { [1] = SpriteTex }, 4)
			expect(buffer.readu32(PixBuf, (4 * 64 + 8) * 4)).to.equal(0xFF0000FF)
			expect(buffer.readu32(PixBuf, (22 * 64 + 44) * 4)).to.equal(0xFF0000FF)

			-- TextureTableHelper resampling across multiple-of-4 and odd target widths
			const SrcTex = buffer.create(8 * 8 * 4)
			buffer.fill(SrcTex, 0, 0xAB, 8 * 8 * 4)
			const Res64 = TextureTableHelper.ResampleTextureBuffer(SrcTex, 8, 8, 64)
			const Res13 = TextureTableHelper.ResampleTextureBuffer(SrcTex, 8, 8, 13)
			expect(buffer.readu32(Res64, 0)).to.equal(0xABABABAB)
			expect(buffer.readu32(Res13, (12 * 13 + 12) * 4)).to.equal(0xABABABAB)
		end)

		it("enforces 800x600 ceiling, compact EntityBvh + zero-alloc sharded prep, auto-growing stage/bins, 4-slot lazy tex cache, and StripZ sprites", function()
			const BvhBuildHelper = require(SharedRenderCulling:WaitForChild("BvhBuildHelper")) :: any
			const WorkerPrepHelper = require(RenderFolder:WaitForChild("Worker"):WaitForChild("WorkerPrepHelper")) :: any
			const ParallelWorkerHelper = require(RenderFolder:WaitForChild("Worker"):WaitForChild("ParallelWorkerHelper")) :: any

			expect(RenderConfig.RenderWidth).to.equal(320)
			expect(RenderConfig.RenderHeight).to.equal(240)

			-- 1. Compact EntityBvh: lazy Packed, no Centroids, freed BuildMetaBuf, trimmed Nodes
			const Storage = TestHelper.CreateTestStorage(16)
			TestHelper.SpawnEntity(Storage, CFrame.new(0, -4, -14), Vector3.new(40, 2, 40))
			for i = 1, 5 do
				TestHelper.SpawnEntity(Storage, CFrame.new((i - 3) * 3, -1, -12 - i * 2), Vector3.new(2, 4, 2))
			end
			const BvhObj = EntityBvh.new(16) :: any
			expect(BvhObj.PackedCapacity).to.equal(0)
			expect(buffer.len(BvhObj.Packed.Position)).to.equal(0)
			expect(BvhObj.Tree.Centroids).to.equal(nil)
			EntityBvh.Update(BvhObj, Storage, 6)
			expect(BvhBuildHelper.GetRetainedScratchBytes()).to.equal(0)
			expect(buffer.len(BvhObj.Tree.Nodes)).to.equal(BvhObj.Tree.NodeCount * 32)

			-- 2. Zero-alloc bucketed WorkerPrepHelper + compact shadow StageOutput
			const Cam = BuildCamera(128, 128)
			const PrepWorker = WorkerPrepHelper.CreateWorkerPrepState()
			expect(PrepWorker.StageOutput.MaxUntex <= 512).to.equal(true)
			WorkerPrepHelper.ApplyWorkerScene(
				PrepWorker,
				Storage.Position, Storage.Size, Storage.Direction, Storage.Visual, Storage.Settings,
				Storage.VersionBuffer, 6, 1, 1
			)
			const Ids1, Depths1, Cull1 = WorkerPrepHelper.RunShardedPrep(PrepWorker, 1, 2, Cam, 14)
			const Ids2, Depths2, Cull2 = WorkerPrepHelper.RunShardedPrep(PrepWorker, 1, 2, Cam, 14)
			expect(Cull1).to.equal(Cull2)
			if Cull1 > 0 then
				expect(Ids1).to.equal(Ids2)
				expect(Depths1).to.equal(Depths2)
			end

			-- 3. Auto-growing StageOutput in RenderEmitHelper
			const GrowOut: RenderEmitHelper.StageOutput = {
				UntexTris = buffer.create(2 * 32),
				UntexBounds = buffer.create(2 * 4),
				UntexCount = 0,
				MaxUntex = 2,
				TexTris = buffer.create(2 * 64),
				TexBounds = buffer.create(2 * 4),
				TexCount = 0,
				MaxTex = 2,
				RowWorkDiff = buffer.create(65 * 4),
			}
			for k = 1, 6 do
				RenderEmitHelper.EmitUntexTriangle(GrowOut, 63, 63, 0, 0, 0.5, 0, 20, 0.5, 20, 0, 0.5, 0xFFFFFFFF)
				RenderEmitHelper.EmitTexTriangle(GrowOut, 63, 63, 0, 0, 0.5, 0, 0, 0, 20, 0.5, 0, 1, 20, 0, 0.5, 1, 0, 0xFFFFFFFF, 1)
			end
			expect(GrowOut.UntexCount).to.equal(6)
			expect(GrowOut.TexCount).to.equal(6)
			expect(GrowOut.MaxUntex >= 6).to.equal(true)
			expect(GrowOut.MaxTex >= 6).to.equal(true)

			-- 4. Lazy 4-slot TileTextureCache
			const TexCacheAny = TileTextureCache :: any
			expect(TexCacheAny.CacheSize).to.equal(4)
			const DummySrcTex = buffer.create(64 * 64 * 4)
			buffer.fill(DummySrcTex, 0, 0x80, 64 * 64 * 4)
			for c = 1, 10 do
				TileTextureCache.GetShadedTexture(DummySrcTex, 0xFF000000 + c * 17, 64, 64)
			end
			expect(TexCacheAny.GetAllocatedBytes() <= 4 * 64 * 64 * 4).to.equal(true)

			-- 5. StripZ inline sprite compositing vs full-band ZBuffer reference + 1-slot BandPixelBuf
			const WorkerSt = ParallelWorkerHelper.CreateState() :: any
			expect(#WorkerSt.BandPoolBufs).to.equal(1)
			expect(WorkerSt.BandZPoolBufs).to.equal(nil)
			expect(WorkerSt.OptionalBandZBuf).to.equal(nil)

			const SpriteTex = buffer.create(4 * 4 * 4)
			buffer.fill(SpriteTex, 0, 0xFF, 4 * 4 * 4)
			const SpriteBuf = buffer.create(2 * 48)
			-- Sprite 0 spans across the Y=31..32 tile-strip boundary (behind geometry Z=0.5 -> occluded inside triangle, visible outside!)
			QuadRendererHelper.WriteSpriteRecord(SpriteBuf, 0, 0.25, 4, 55, 24, 42, 4, 24, 1 / 52, 1 / 19, 1, 128, false, 0, 1, 0)
			-- Sprite 1 in front of geometry Z=0.5 (draws red)
			QuadRendererHelper.WriteSpriteRecord(SpriteBuf, 1, 0.85, 6, 22, 6, 22, 6, 6, 1 / 17, 1 / 17, 1, 128, true, 1, 0.2, 0.2)

			const GeoBuf = buffer.create(32)
			buffer.writei16(GeoBuf, 0, 0); buffer.writei16(GeoBuf, 2, 0); buffer.writef32(GeoBuf, 4, 0.5 / (48 * 48))
			buffer.writei16(GeoBuf, 8, 0); buffer.writei16(GeoBuf, 10, 48); buffer.writef32(GeoBuf, 12, 0.5 / (48 * 48))
			buffer.writei16(GeoBuf, 16, 48); buffer.writei16(GeoBuf, 18, 0); buffer.writef32(GeoBuf, 20, 0.5 / (48 * 48))
			buffer.writeu32(GeoBuf, 24, 0xFFFF0000)

			const RefPix = buffer.create(64 * 32 * 4)
			const RefZ = buffer.create(64 * 32 * 4)
			const TexMap = { [1] = SpriteTex }
			TileRasterizerMath.RasterizeBandDual({
				UntexBuf = GeoBuf, UntexBytes = 32, TexBuf = buffer.create(0), TexBytes = 0,
				TextureBuffers = TexMap, TextureWidth = 4, TextureHeight = 4,
				ActiveWidth = 64, ActiveHeight = 64, BandPixelBuf = RefPix, BandZBuf = RefZ,
				BandStartY = 0, BandEndY = 63,
			})
			QuadRendererHelper.RasterizeSpriteBand(RefPix, RefZ, 64, 0, 63, SpriteBuf, 2, TexMap, 4)

			const StripPix = buffer.create(64 * 32 * 4)
			TileRasterizerMath.RasterizeBandDual({
				UntexBuf = GeoBuf, UntexBytes = 32, TexBuf = buffer.create(0), TexBytes = 0,
				TextureBuffers = TexMap, TextureWidth = 4, TextureHeight = 4,
				ActiveWidth = 64, ActiveHeight = 64, BandPixelBuf = StripPix, BandZBuf = nil,
				BandStartY = 0, BandEndY = 63,
				SpriteBuf = SpriteBuf, SpriteCount = 2,
			} :: any)

			for Off = 0, 64 * 32 * 4 - 4, 4 do
				if buffer.readu32(StripPix, Off) ~= buffer.readu32(RefPix, Off) then
					expect(buffer.readu32(StripPix, Off)).to.equal(buffer.readu32(RefPix, Off))
					break
				end
			end
			Shadows.Clear()
		end)

		it("renders only odd scanlines into packed half-height buffers and culls even-only slivers across staging, binning, sprites, and partitioning", function()
			const RendererStateHelper = require(RenderFolder:WaitForChild("Renderer"):WaitForChild("RendererStateHelper"))
			const RasterAny = TileRasterizerMath :: { [string]: any }
			expect(type(RasterAny.GetPackedRowCount)).to.equal("function")
			expect(RasterAny.GetPackedRowCount(0, 239)).to.equal(120)
			expect(RasterAny.GetPackedRowCount(16, 47)).to.equal(16)
			expect(RasterAny.GetPackedRowCount(4, 4)).to.equal(0)

			-- 1. Half-height display ImageSize preserving logical Width x Height
			const State = RendererStateHelper.CreateState({ Width = 128, Height = 96, MatchViewportAspect = false })
			expect(State.Width).to.equal(128)
			expect(State.Height).to.equal(96)
			expect(State.ImageSize).to.equal(Vector2.new(128, 48))

			-- 2. RenderEmitHelper culls even-row-only slivers and tightens emitted bounds to odd rows
			const _, EmitOut = CreateStageIO(64, 16)
			-- Triangle spans Y = -4..0 -> clamped [0, 0] (even row only) => must be culled
			RenderEmitHelper.EmitUntexTriangle(EmitOut, 63, 63, 10, -4, 0.5, 10, 0, 0.5, 30, 0, 0.5, 0xFF00FF00)
			expect(EmitOut.UntexCount).to.equal(0)
			-- Triangle spans Y = 0..32 -> clamped odd bounds must tighten to [1, 31] (no spillover into tile row 1)
			RenderEmitHelper.EmitUntexTriangle(EmitOut, 63, 63, 4, 0, 0.5, 4, 32, 0.5, 28, 0, 0.5, 0xFF224466)
			expect(EmitOut.UntexCount).to.equal(1)
			expect(buffer.readu16(EmitOut.UntexBounds, 0)).to.equal(1)
			expect(buffer.readu16(EmitOut.UntexBounds, 2)).to.equal(31)

			-- 3. TileRasterizerMath renders only odd rows into exact Width * (Height // 2) * 4 packed buffer
			const TriBuf = buffer.create(2 * 32)
			-- Tri 0: spans Y = 2..6 (odd rows 3 and 5 => packed rows 1 and 2)
			const Area0 = (24 - 4) * (6 - 2)
			buffer.writei16(TriBuf, 0, 4); buffer.writei16(TriBuf, 2, 2); buffer.writef32(TriBuf, 4, 0.5 / Area0)
			buffer.writei16(TriBuf, 8, 4); buffer.writei16(TriBuf, 10, 6); buffer.writef32(TriBuf, 12, 0.5 / Area0)
			buffer.writei16(TriBuf, 16, 24); buffer.writei16(TriBuf, 18, 2); buffer.writef32(TriBuf, 20, 0.5 / Area0)
			buffer.writeu32(TriBuf, 24, 0xFF33AA55)
			-- Tri 1: covers only even row Y = 10 when clamped to band [10, 10] or even sliver; also check packed rows outside [1, 2]
			const Area1 = (50 - 30) * (10 - 6)
			buffer.writei16(TriBuf, 32, 30); buffer.writei16(TriBuf, 34, 6); buffer.writef32(TriBuf, 36, 0.5 / Area1)
			buffer.writei16(TriBuf, 40, 30); buffer.writei16(TriBuf, 42, 10); buffer.writef32(TriBuf, 44, 0.5 / Area1)
			buffer.writei16(TriBuf, 48, 50); buffer.writei16(TriBuf, 50, 6); buffer.writef32(TriBuf, 52, 0.5 / Area1)
			buffer.writeu32(TriBuf, 56, 0xFFAA3355)

			const OddPix = buffer.create(64 * 32 * 4)
			TileRasterizerMath.RasterizeBandDual({
				UntexBuf = TriBuf, UntexBytes = 32, TexBuf = buffer.create(0), TexBytes = 0,
				TextureBuffers = {}, TextureWidth = 64, TextureHeight = 64,
				ActiveWidth = 64, ActiveHeight = 64, BandPixelBuf = OddPix, BandZBuf = nil,
				BandStartY = 0, BandEndY = 63,
			})
			expect(buffer.readu32(OddPix, (0 * 64 + 6) * 4)).to.equal(0)
			expect(buffer.readu32(OddPix, (1 * 64 + 6) * 4)).to.equal(0xFF33AA55)
			expect(buffer.readu32(OddPix, (2 * 64 + 6) * 4)).to.equal(0xFF33AA55)
			expect(buffer.readu32(OddPix, (3 * 64 + 6) * 4)).to.equal(0)

			-- 4. QuadRendererHelper rejects even-row-only sprites in HasBandOverlap
			const EvenSprite = buffer.create(48)
			QuadRendererHelper.WriteSpriteRecord(EvenSprite, 0, 0.5, 4, 20, 8, 8, 4, 8, 1 / 17, 1, 1, 128, false, 1, 1, 1)
			expect(QuadRendererHelper.HasBandOverlap(EvenSprite, 1, 0, 63)).to.equal(false)

			-- 5. WorkerPartitionHelper snaps band ends to 4-row boundaries so interlaced fields stay balanced
			const BandStarts, BandEnds = table.create(6, 0), table.create(6, 0)
			const Diff = buffer.create(241 * 4)
			buffer.writei32(Diff, 0, 100)
			buffer.writei32(Diff, 240 * 4, -100)
			WorkerPartitionHelper.PartitionWorkerBands(
				Diff, buffer.create(240 * 4), buffer.create(240), 240, 6, BandStarts, BandEnds, nil, nil, nil, true
			)
			for w = 1, 6 do
				expect(bit32.band(BandStarts[w], 3)).to.equal(0)
				expect(bit32.band(BandEnds[w], 3)).to.equal(3)
			end
		end)

		it("interlaces every second odd row across FieldPhase 0 and 1, culls inactive-field slivers, and weaves into composite buffer", function()
			const BufferHelper = require(RenderRasterizer:WaitForChild("BufferHelper")) :: { [string]: any }
			const RasterAny = TileRasterizerMath :: { [string]: any }
			expect(RasterAny.GetPackedRowCount(0, 239, 0)).to.equal(60)
			expect(RasterAny.GetPackedRowCount(0, 239, 1)).to.equal(60)
			expect(RasterAny.GetPackedRowCount(0, 31, 0)).to.equal(8)
			expect(RasterAny.GetPackedRowCount(0, 31, 1)).to.equal(8)
			expect(RasterAny.GetPackedRowCount(2, 4, 0)).to.equal(0)
			expect(RasterAny.GetPackedRowCount(2, 4, 1)).to.equal(1)

			-- Triangle spans Y = 1..9 (Phase 0 hits Y=1,5,9 -> field rows 0,1,2; Phase 1 hits Y=3,7 -> field rows 0,1)
			const TriBuf = buffer.create(32)
			const Area = (40 - 4) * (9 - 1)
			buffer.writei16(TriBuf, 0, 4); buffer.writei16(TriBuf, 2, 1); buffer.writef32(TriBuf, 4, 0.5 / Area)
			buffer.writei16(TriBuf, 8, 4); buffer.writei16(TriBuf, 10, 9); buffer.writef32(TriBuf, 12, 0.5 / Area)
			buffer.writei16(TriBuf, 16, 40); buffer.writei16(TriBuf, 18, 1); buffer.writef32(TriBuf, 20, 0.5 / Area)
			buffer.writeu32(TriBuf, 24, 0xFF11AA22)

			const Phase0Field = buffer.create(64 * 16 * 4)
			const Phase1Field = buffer.create(64 * 16 * 4)
			TileRasterizerMath.RasterizeBandDual({
				UntexBuf = TriBuf, UntexBytes = 32, TexBuf = buffer.create(0), TexBytes = 0,
				TextureBuffers = {}, TextureWidth = 64, TextureHeight = 64,
				ActiveWidth = 64, ActiveHeight = 64, BandPixelBuf = Phase0Field, BandZBuf = nil,
				BandStartY = 0, BandEndY = 63, FieldPhase = 0,
			} :: any)
			-- Change color on phase 1 to confirm weaving preserves phase 0 rows intact
			buffer.writeu32(TriBuf, 24, 0xFFCC4488)
			TileRasterizerMath.RasterizeBandDual({
				UntexBuf = TriBuf, UntexBytes = 32, TexBuf = buffer.create(0), TexBytes = 0,
				TextureBuffers = {}, TextureWidth = 64, TextureHeight = 64,
				ActiveWidth = 64, ActiveHeight = 64, BandPixelBuf = Phase1Field, BandZBuf = nil,
				BandStartY = 0, BandEndY = 63, FieldPhase = 1,
			} :: any)

			-- Phase 0: Y=1 (row 0), Y=5 (row 1), Y=9 (row 2) drawn; Y=13 (row 3) empty
			expect(buffer.readu32(Phase0Field, (0 * 64 + 6) * 4)).to.equal(0xFF11AA22)
			expect(buffer.readu32(Phase0Field, (1 * 64 + 6) * 4)).to.equal(0xFF11AA22)
			expect(buffer.readu32(Phase0Field, (3 * 64 + 6) * 4)).to.equal(0)
			-- Phase 1: Y=3 (row 0), Y=7 (row 1) drawn; Y=11 (row 2) empty
			expect(buffer.readu32(Phase1Field, (0 * 64 + 6) * 4)).to.equal(0xFFCC4488)
			expect(buffer.readu32(Phase1Field, (1 * 64 + 6) * 4)).to.equal(0xFFCC4488)
			expect(buffer.readu32(Phase1Field, (2 * 64 + 6) * 4)).to.equal(0)

			-- Weave Phase 0 then Phase 1 into a half-height 64x32 composite buffer
			expect(type(BufferHelper.WeaveInterlacedBand)).to.equal("function")
			const Composite = buffer.create(64 * 32 * 4)
			BufferHelper.WeaveInterlacedBand(Composite, Phase0Field, 64, 0, 63, 0)
			expect(buffer.readu32(Composite, (0 * 64 + 6) * 4)).to.equal(0xFF11AA22) -- Y=1
			expect(buffer.readu32(Composite, (1 * 64 + 6) * 4)).to.equal(0)          -- Y=3 untouched
			expect(buffer.readu32(Composite, (2 * 64 + 6) * 4)).to.equal(0xFF11AA22) -- Y=5

			BufferHelper.WeaveInterlacedBand(Composite, Phase1Field, 64, 0, 63, 1)
			expect(buffer.readu32(Composite, (0 * 64 + 6) * 4)).to.equal(0xFF11AA22) -- Y=1 preserved!
			expect(buffer.readu32(Composite, (1 * 64 + 6) * 4)).to.equal(0xFFCC4488) -- Y=3 updated!
			expect(buffer.readu32(Composite, (2 * 64 + 6) * 4)).to.equal(0xFF11AA22) -- Y=5 preserved!
			expect(buffer.readu32(Composite, (3 * 64 + 6) * 4)).to.equal(0xFFCC4488) -- Y=7 updated!

			-- QuadRendererHelper interlaced overlap & rasterization
			const Phase1OnlySprite = buffer.create(48)
			QuadRendererHelper.WriteSpriteRecord(Phase1OnlySprite, 0, 0.8, 4, 20, 3, 3, 4, 3, 1 / 17, 1, 1, 128, false, 1, 1, 1)
			const QuadAny = QuadRendererHelper :: { [string]: any }
			expect(QuadAny.HasBandOverlap(Phase1OnlySprite, 1, 0, 63, 0)).to.equal(false)
			expect(QuadAny.HasBandOverlap(Phase1OnlySprite, 1, 0, 63, 1)).to.equal(true)

			const SpriteTex = buffer.create(4 * 4 * 4)
			buffer.fill(SpriteTex, 0, 0xFF, 4 * 4 * 4)
			const SpriteFieldPix, SpriteFieldZ = buffer.create(64 * 16 * 4), buffer.create(64 * 16 * 4)
			QuadAny.RasterizeSpriteBand(SpriteFieldPix, SpriteFieldZ, 64, 0, 63, Phase1OnlySprite, 1, { [1] = SpriteTex }, 4, 1)
			expect(buffer.readu32(SpriteFieldPix, (0 * 64 + 8) * 4)).to.equal(0xFFFFFFFF)
			expect(buffer.readu32(SpriteFieldPix, (1 * 64 + 8) * 4)).to.equal(0)

			-- Fixed ScanlineBandCount config, resize-frame field seeding, and low-height 4-row band partitioning
			const SystemsConfigs = require(SharedFolder:WaitForChild("Configs"):WaitForChild("SystemsConfigs")) :: { [string]: any }
			const ScanlineBandCount = (RenderConfig :: { [string]: any }).ScanlineBandCount :: number?
			expect(type(ScanlineBandCount) == "number" and (ScanlineBandCount :: number) >= 1).to.equal(true)
			expect(SystemsConfigs.ScanlineBandCount).to.equal(ScanlineBandCount)

			-- SeedOtherField populates both paired odd rows on Phase 0 and Phase 1 resize frames
			const SeedComposite0 = buffer.create(64 * 32 * 4)
			BufferHelper.WeaveInterlacedBand(SeedComposite0, Phase0Field, 64, 0, 63, 0, true)
			expect(buffer.readu32(SeedComposite0, (0 * 64 + 6) * 4)).to.equal(0xFF11AA22) -- Y=1
			expect(buffer.readu32(SeedComposite0, (1 * 64 + 6) * 4)).to.equal(0xFF11AA22) -- Y=3 seeded from Y=1
			expect(buffer.readu32(SeedComposite0, (2 * 64 + 6) * 4)).to.equal(0xFF11AA22) -- Y=5
			expect(buffer.readu32(SeedComposite0, (3 * 64 + 6) * 4)).to.equal(0xFF11AA22) -- Y=7 seeded from Y=5

			const SeedComposite1 = buffer.create(64 * 32 * 4)
			BufferHelper.WeaveInterlacedBand(SeedComposite1, Phase1Field, 64, 0, 63, 1, true)
			expect(buffer.readu32(SeedComposite1, (0 * 64 + 6) * 4)).to.equal(0xFFCC4488) -- Y=1 seeded from Y=3
			expect(buffer.readu32(SeedComposite1, (1 * 64 + 6) * 4)).to.equal(0xFFCC4488) -- Y=3
			expect(buffer.readu32(SeedComposite1, (2 * 64 + 6) * 4)).to.equal(0xFFCC4488) -- Y=5 seeded from Y=7
			expect(buffer.readu32(SeedComposite1, (3 * 64 + 6) * 4)).to.equal(0xFFCC4488) -- Y=7

			-- Skewed workload at low downscaled heights (24, 48) still reserves 4 rows per worker with zero gaps
			for _, LowHeight in ipairs({ 24, 48 }) do
				const LowStarts, LowEnds = table.create(6, 0), table.create(6, 0)
				const LowDiff = buffer.create((LowHeight + 1) * 4)
				buffer.writei32(LowDiff, (LowHeight - 4) * 4, 10000)
				buffer.writei32(LowDiff, LowHeight * 4, -10000)
				WorkerPartitionHelper.PartitionWorkerBands(
					LowDiff, buffer.create(LowHeight * 4), buffer.create(LowHeight), LowHeight, 6, LowStarts, LowEnds
				)
				expect(LowStarts[1]).to.equal(0)
				expect(LowEnds[6]).to.equal(LowHeight - 1)
				for w = 1, 6 do
					expect(LowEnds[w] - LowStarts[w] + 1 >= 4).to.equal(true)
					expect(bit32.band(LowStarts[w], 3)).to.equal(0)
					expect(bit32.band(LowEnds[w], 3)).to.equal(3)
					if w > 1 then
						expect(LowStarts[w]).to.equal(LowEnds[w - 1] + 1)
					end
				end
			end
		end)

		it("keeps shadows stable across camera rotations, off-screen casters, resolution changes, distance priority, and Plane receivers", function()
			Shadows.Clear()
			const RendererCallbackHelper =
				require(RenderFolder:WaitForChild("Renderer"):WaitForChild("RendererCallbackHelper"))
			const WorkerPrepHelper = require(RenderFolder:WaitForChild("Worker"):WaitForChild("WorkerPrepHelper"))
			const ShadowsRayHelper = require(RenderFolder:WaitForChild("Shadows"):WaitForChild("ShadowsRayHelper"))

			-- 1. Closest-first deterministic caster selection (far casters spawned first must not evict near casters)
			const DistStorage = TestHelper.CreateTestStorage(24)
			for i = 1, 10 do
				TestHelper.SpawnEntity(DistStorage, CFrame.new((i - 5.5) * 4, 0, -100 - i * 2), Vector3.new(2, 4, 2))
			end
			const NearIds: { [number]: boolean } = {}
			for i = 1, 4 do
				const Id = TestHelper.SpawnEntity(DistStorage, CFrame.new((i - 2.5) * 3, 0, -10 - i), Vector3.new(2, 4, 2))
				NearIds[Id - 1] = true
			end
			const DistBvh = EntityBvh.new(24)
			EntityBvh.Update(DistBvh, DistStorage, 14)
			const DistCam = BuildCamera(128, 128)
			const DistVis = EntityBvh.Cull(DistBvh, DistCam)
			const PickedCasters = table.create(4, 0)
			const PickedCount = ShadowsMath.CollectVisibleCasters(DistBvh, DistStorage, DistVis, DistCam.Pos, PickedCasters, 4)
			expect(PickedCount).to.equal(4)
			for i = 1, 4 do
				expect(NearIds[PickedCasters[i]]).to.equal(true)
			end

			-- 2. Off-screen caster right outside left frustum edge still casts its shadow onto visible ground in front
			const OffCam: any = BuildCamera(128, 128)
			const OffScratch, OffOut = CreateStageIO(128, 128)
			const OffStorage = TestHelper.CreateTestStorage(8)
			TestHelper.SpawnEntity(OffStorage, CFrame.new(0, -4, -12), Vector3.new(120, 2, 120))
			-- At ClockTime=14, SunX < 0, SunZ = -0.35 -> shadows cast toward +X and +Z; pillar at (-22, 5, -20) stands on ground Y=-3 off the left edge of OffCam
			TestHelper.SpawnEntity(OffStorage, CFrame.new(-22, 5, -20), Vector3.new(4, 16, 4))
			const OffBvh = EntityBvh.new(8)
			EntityBvh.Update(OffBvh, OffStorage, 2)
			const OffVis = EntityBvh.Cull(OffBvh, OffCam)
			expect(OffVis).to.equal(1)
			Shadows.Clear()
			Shadows.Stage(OffBvh, OffStorage, OffVis, OffCam, OffScratch, OffOut, 14)
			expect(OffOut.UntexCount > 0).to.equal(true)

			-- 3. Plane-tagged receiver hits at PosY (rendered plane height) instead of PosY + SizeY * 0.5
			const PlaneStorage = TestHelper.CreateTestStorage(4)
			const FloorId = TestHelper.SpawnEntity(PlaneStorage, CFrame.new(0, 10, -10), Vector3.new(40, 2, 40), VerticeFile.ShapeToId.Plane)
			const PlaneBvh = EntityBvh.new(4)
			EntityBvh.Update(PlaneBvh, PlaneStorage, 1)
			const HitIdx: number, HitDist: number = ShadowsRayHelper.FindGround(PlaneBvh.Tree, PlaneStorage, 0, 14, -10, 99)
			expect(HitIdx).to.equal(FloorId - 1)
			expect(math.abs(HitDist - 4.0) < 1e-3).to.equal(true)

			-- 4. Parallel worker world-space shadows survive a 90-degree camera turn AND resolution change on the next frame
			Shadows.Clear()
			const TurnStorage = TestHelper.CreateTestStorage(16)
			TestHelper.SpawnEntity(TurnStorage, CFrame.new(0, -4, 0), Vector3.new(160, 2, 160))
			-- Caster in front of East-facing camera (X = +16, Z = 0) — completely outside Frame 1's North-facing (-Z) frustum!
			TestHelper.SpawnEntity(TurnStorage, CFrame.new(16, -1, 0), Vector3.new(3, 6, 3))
			-- Caster in front of North-facing camera (X = 0, Z = -16)
			TestHelper.SpawnEntity(TurnStorage, CFrame.new(0, -1, -16), Vector3.new(3, 6, 3))

			const PrepState = RendererCallbackHelper.CreatePrepState(false)
			RendererCallbackHelper.ApplyPrepScene(
				PrepState, TurnStorage.Position, TurnStorage.Size, TurnStorage.Direction, TurnStorage.Visual, TurnStorage.Settings,
				TurnStorage.VersionBuffer, 3, 1, 1
			)
			const WorkerSt = WorkerPrepHelper.CreateWorkerPrepState()
			WorkerPrepHelper.ApplyWorkerScene(
				WorkerSt, TurnStorage.Position, TurnStorage.Size, TurnStorage.Direction, TurnStorage.Visual, TurnStorage.Settings,
				TurnStorage.VersionBuffer, 3, 1, 1
			)

			const CamNorth = BuildCamera(128, 128)
			const Ids1, Depths1, Cull1, SubPos1, SubSize1, SubPar1, SubCnt1, ShBuf1, ShBounds1, ShCnt1, Ep1 =
				WorkerPrepHelper.RunShardedPrep(WorkerSt, 1, 1, CamNorth, 14)
			expect(ShCnt1 > 0).to.equal(true)
			RendererCallbackHelper.RunPrepWorkerChunk(
				PrepState, 1, 1, 0, 127, buffer.create(128 * 4),
				Ids1, Depths1, Cull1, SubPos1, SubSize1, SubPar1, SubCnt1, ShBuf1, ShBounds1, ShCnt1, 128, 128, Ep1
			)

			-- Frame 2: rotate camera 90 degrees right (looking +X) AND downscale to 96x96
			const CamEast: any = BuildCamera(96, 96)
			CamEast.Right = vector.create(0, 0, 1)
			CamEast.Up = vector.create(0, 1, 0)
			CamEast.Look = vector.create(1, 0, 0)
			CamEast.CamColX = vector.create(0, 0, 1)
			CamEast.CamColY = vector.create(0, 1, 0)
			CamEast.CamColZ = vector.create(1, 0, 0)
			const CamEastBuf = buffer.create(120 + RenderConfig.MaxWorkerSlots * 4)
			RenderMath.PackCameraFrame(CamEastBuf, CamEast, 14, { 1 }, 1)

			local DispatchedShadowBytes = 0 :: number
			const MockWorker = {
				SendMessage = function(_self: any, _Topic: string, ...: any)
					const ShadowBytes = select(15, ...) :: number
					DispatchedShadowBytes += ShadowBytes or 0
				end,
			}
			RendererCallbackHelper.RunPrepFrame(PrepState, { MockWorker } :: any, 2, CamEastBuf, buffer.create(0), 0, false)
			expect(PrepState.UsedWorkerPrepChunks).to.equal(true)
			expect(DispatchedShadowBytes > 0).to.equal(true)

			Shadows.Clear()
		end)
	end)

	describe("Empirical Sub-Band & Holistic Slack-Filled Parallel Balancing", function()
		it("calibrates 4px sub-bands from strip timings, folds StageElapsed, and min-max partitions horizon spikes", function()
			const RasterInfoBuffer = require(RenderRasterizer:WaitForChild("RasterInfoBuffer")) :: any
			const WorkerItemOrganizer = require(RenderRasterizer:WaitForChild("WorkerItemOrganizer"))

			expect(type(RasterInfoBuffer.CalibrateStripTiming)).to.equal("function")
			expect(type(RasterInfoBuffer.AddStageBandTiming)).to.equal("function")
			expect(type(RasterInfoBuffer.SumBandWork)).to.equal("function")

			const BandInfo = buffer.create(32 * 4)
			for Row = 0, 3 do
				buffer.writeu32(BandInfo, Row * 4, 10)
			end
			for Row = 4, 7 do
				buffer.writeu32(BandInfo, Row * 4, 90)
			end
			RasterInfoBuffer.CalibrateStripTiming(BandInfo, 0, 32, 0.001)
			const Quad0Row = buffer.readu32(BandInfo, 0) :: number
			const Quad1Row = buffer.readu32(BandInfo, 4 * 4) :: number
			const EmptyQuadRow = buffer.readu32(BandInfo, 16 * 4) :: number
			expect(Quad1Row > Quad0Row * 4).to.equal(true)
			expect(buffer.readu32(BandInfo, 1 * 4)).to.equal(Quad0Row)
			expect(buffer.readu32(BandInfo, 5 * 4)).to.equal(Quad1Row)
			expect(EmptyQuadRow >= 1).to.equal(true)

			const BeforeStage = Quad1Row
			RasterInfoBuffer.AddStageBandTiming(BandInfo, 32, 0.0005)
			const AfterStage = buffer.readu32(BandInfo, 4 * 4) :: number
			expect(AfterStage > BeforeStage).to.equal(true)
			expect(buffer.readu32(BandInfo, 5 * 4)).to.equal(AfterStage)

			const Height = 480
			const InfoState = RasterInfoBuffer.Create(Height)
			const HorizonSlice = buffer.create(Height * 4)
			for Row = 0, Height - 1 do
				const Cost = if Row >= 200 and Row < 248 then 1000 else 10
				buffer.writeu32(HorizonSlice, Row * 4, Cost)
			end
			RasterInfoBuffer.ApplyBandSlice(InfoState, 0, Height - 1, HorizonSlice, 1)

			const Starts = table.create(6, 0) :: { number }
			const Ends = table.create(6, 0) :: { number }
			const RowToWorker = buffer.create(Height)
			WorkerItemOrganizer.PartitionBandsFromInfo(
				InfoState, buffer.create(Height * 4), RowToWorker, buffer.create((Height + 1) * 4),
				Height, 6, Starts, Ends, nil
			)

			expect(Starts[1]).to.equal(0)
			expect(Ends[6]).to.equal(Height - 1)
			local MaxBandCost = 0 :: number
			local TotalCost = 0 :: number
			for w = 1, 6 do
				expect(bit32.band(Starts[w], 3)).to.equal(0)
				expect(bit32.band(Ends[w], 3)).to.equal(3)
				if w > 1 then
					expect(Starts[w]).to.equal(Ends[w - 1] + 1)
				end
				const BandCost = RasterInfoBuffer.SumBandWork(InfoState, Starts[w], Ends[w]) :: number
				TotalCost += BandCost
				if BandCost > MaxBandCost then
					MaxBandCost = BandCost
				end
			end
			const IdealMean = TotalCost / 6
			expect(MaxBandCost <= IdealMean * 1.30).to.equal(true)
		end)

		it("cracks EntityBvh into <=32 disjoint subtrees, syncs once, and water-fills Prep slack away from hot bands", function()
			Shadows.Clear()
			const WorkerSlackModule = RenderFolder:WaitForChild("Worker"):FindFirstChild("WorkerSlackHelper") :: ModuleScript?
			expect(WorkerSlackModule ~= nil).to.equal(true)
			if not WorkerSlackModule then
				return
			end
			const WorkerSlackHelper = require(WorkerSlackModule) :: any
			const WorkerPrepHelper = require(RenderFolder:WaitForChild("Worker"):WaitForChild("WorkerPrepHelper")) :: any
			const RendererCallbackHelper =
				require(RenderFolder:WaitForChild("Renderer"):WaitForChild("RendererCallbackHelper")) :: any

			const Storage = TestHelper.CreateTestStorage(48)
			TestHelper.SpawnEntity(Storage, CFrame.new(0, -5, -20), Vector3.new(200, 2, 200))
			for i = 1, 30 do
				const X = ((i - 1) % 6 - 2.5) * 6
				const Z = -10 - ((i - 1) // 6) * 8
				TestHelper.SpawnEntity(Storage, CFrame.new(X, -2, Z), Vector3.new(2, 4, 2))
			end

			const FullBvh = EntityBvh.new(48)
			EntityBvh.Update(FullBvh, Storage, 31)
			const Cam = BuildCamera(160, 120)
			const RefVisCount = EntityBvh.Cull(FullBvh, Cam)
			expect(RefVisCount > 10).to.equal(true)
			const RefSeen: { [number]: boolean } = {}
			for i = 0, RefVisCount - 1 do
				RefSeen[buffer.readu32(FullBvh.Visible, i * 4)] = true
			end

			const RootBuf = buffer.create(32 * 4)
			const SubCount: number = WorkerSlackHelper.CollectSubtrees(FullBvh.Tree, Cam.Pos, RootBuf, 16)
			expect(SubCount >= 2 and SubCount <= 16).to.equal(true)

			const FullMask = if SubCount == 32 then 0xFFFFFFFF else bit32.lshift(1, SubCount) - 1
			const BandLoads = { 200, 250, 2600, 2800, 300, 220 }
			const SubCosts = table.create(32, 100) :: { number }
			const Owners = table.create(32, 0) :: { number }
			const OutMasks = table.create(6, 0) :: { number }

			WorkerSlackHelper.AssignSlackMasks(BandLoads, 6, SubCosts, SubCount, Owners, OutMasks)
			expect(OutMasks[3]).to.equal(0)
			expect(OutMasks[4]).to.equal(0)

			local UnionMask = 0 :: number
			for w = 1, 6 do
				expect(bit32.band(UnionMask, OutMasks[w])).to.equal(0)
				UnionMask = bit32.bor(UnionMask, OutMasks[w])
			end
			expect(UnionMask).to.equal(FullMask)

			local ShardedVisTotal = 0 :: number
			const ShardedSeen: { [number]: number } = {}
			for w = 1, 6 do
				const WorkerBvh = EntityBvh.new(48)
				EntityBvh.Update(WorkerBvh, Storage, 31)
				const Count = (EntityBvh.Cull :: any)(WorkerBvh, Cam, nil, nil, RootBuf, SubCount, OutMasks[w]) :: number
				if OutMasks[w] == 0 then
					expect(Count).to.equal(0)
				end
				for i = 0, Count - 1 do
					const Id = buffer.readu32(WorkerBvh.Visible, i * 4)
					ShardedSeen[Id] = (ShardedSeen[Id] or 0) + 1
					ShardedVisTotal += 1
				end
			end
			expect(ShardedVisTotal).to.equal(RefVisCount)
			for Id in RefSeen do
				expect(ShardedSeen[Id]).to.equal(1)
			end

			-- End-to-end RunPrepFrame -> "Sync Bvh" + "Stage And Rasterize" SubtreeMask -> RunShardedPrep -> Frame 2 merge
			const PrepState = RendererCallbackHelper.CreatePrepState(false)
			RendererCallbackHelper.ApplyPrepScene(
				PrepState, Storage.Position, Storage.Size, Storage.Direction, Storage.Visual, Storage.Settings,
				Storage.VersionBuffer, 31, 1, 1
			)
			const WorkerStates = {}
			const DispatchedMasks = table.create(6, 0) :: { number }
			local SyncedBvhCount = 0 :: number
			const MockWorkers = {}
			for w = 1, 6 do
				WorkerStates[w] = WorkerPrepHelper.CreateWorkerPrepState()
				WorkerPrepHelper.ApplyWorkerScene(
					WorkerStates[w], Storage.Position, Storage.Size, Storage.Direction, Storage.Visual, Storage.Settings,
					Storage.VersionBuffer, 31, 1, 1
				)
				MockWorkers[w] = {
					SendMessage = function(_self: any, Topic: string, ...: any)
						if Topic == "Sync Bvh" then
							SyncedBvhCount += 1
							WorkerPrepHelper.ApplyWorkerBvh(WorkerStates[w], ...)
						elseif Topic == "Stage And Rasterize" then
							DispatchedMasks[w] = (select(19, ...) :: number?) or 0
						end
					end,
				}
			end

			const CamBuf = buffer.create(120 + RenderConfig.MaxWorkerSlots * 4)
			RenderMath.PackCameraFrame(CamBuf, Cam, 14, nil, 6)
			RendererCallbackHelper.RunPrepFrame(PrepState, MockWorkers :: any, 1, CamBuf, buffer.create(0), 0, false)
			expect(SyncedBvhCount).to.equal(6)

			local DispatchedUnion = 0 :: number
			local TotalMergedCulled = 0 :: number
			for w = 1, 6 do
				expect(bit32.band(DispatchedUnion, DispatchedMasks[w])).to.equal(0)
				DispatchedUnion = bit32.bor(DispatchedUnion, DispatchedMasks[w])
				const Ids, Depths, CullCnt, SubP, SubS, SubPar, SubCnt, ShT, ShB, ShCnt, Ep, MaskUsed, PrepTicks =
					WorkerPrepHelper.RunShardedPrep(WorkerStates[w], w, 6, Cam, 14, DispatchedMasks[w])
				TotalMergedCulled += CullCnt
				RendererCallbackHelper.RunPrepWorkerChunk(
					PrepState, 1, w, 0, 19, buffer.create(20 * 4),
					Ids, Depths, CullCnt, SubP, SubS, SubPar, SubCnt, ShT, ShB, ShCnt, 160, 120, Ep, MaskUsed, PrepTicks
				)
			end
			expect(DispatchedUnion > 0).to.equal(true)
			expect(TotalMergedCulled >= RefVisCount).to.equal(true)

			-- Frame 2: clean scene must NOT re-broadcast "Sync Bvh"
			SyncedBvhCount = 0
			RendererCallbackHelper.RunPrepFrame(PrepState, MockWorkers :: any, 2, CamBuf, buffer.create(0), 0, false)
			expect(SyncedBvhCount).to.equal(0)
			expect(PrepState.UsedWorkerPrepChunks).to.equal(true)

			Shadows.Clear()
		end)
	end)
end
