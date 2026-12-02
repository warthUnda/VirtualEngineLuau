--!strict
--!native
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
			const BandDirect = buffer.create(64 * 64 * 4)
			const HasDrawn: boolean, DirectWritten: boolean = TileEntryEvalHelper.RasterizeTileChain(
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
				BandPixelBuf = buffer.create(Width * 64 * 4), BandZBuf = nil,
				BandStartY = 0, BandEndY = 63, BandInfoBuf = TopBandInfo,
			})
			TileRasterizerMath.RasterizeBandDual({
				UntexBuf = Out.UntexTris, UntexBytes = UCount * 32, TexBuf = Out.TexTris, TexBytes = TCount * 64,
				TextureBuffers = TextureTable.GetAllCachedBuffers(), TextureWidth = 64, TextureHeight = 64,
				ActiveWidth = Width, ActiveHeight = Height,
				BandPixelBuf = buffer.create(Width * 64 * 4), BandZBuf = nil,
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

			const PixelBuf = buffer.create(Width * Height * 4)
			TileRasterizerMath.RasterizeBandDual({
				UntexBuf = Out.UntexTris, UntexBytes = Out.UntexCount * 32,
				TexBuf = Out.TexTris, TexBytes = 0,
				TextureBuffers = TextureTable.GetAllCachedBuffers(), TextureWidth = 64, TextureHeight = 64,
				ActiveWidth = Width, ActiveHeight = Height,
				BandPixelBuf = PixelBuf, BandZBuf = nil, BandStartY = 0, BandEndY = Height - 1,
			})

			-- Sample interior of the shadow on screen (world X=0, Y=-3.5, Z=-17 -> ScreenY ~= 64 + 3.5*Focal/17)
			const SampleY = math.floor(64 + (3.5 * Cam.FocalLength) / 17)
			local ShadowHits: number, GroundBleeds: number = 0, 0
			for Dy = -3, 3 do
				for Dx = -6, 6 do
					const Pix = buffer.readu32(PixelBuf, ((SampleY + Dy) * Width + (64 + Dx)) * 4)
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
	end)
end
