--!strict
--!native
--!optimize 2

--[=[
	@class RendererCallbackHelper
	Prep-worker orchestration (`RunPrepFrame`, `RunPrepRasterInfo`) and main-thread
	band completion (`OnBandReturned`) feeding `Rasterizer.InfoBuffer` for pre-parallel
	item organization without post-stage serial barriers.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const ConfigsFolder = SharedFolder:WaitForChild("Configs")
const RenderRoot = SharedFolder:WaitForChild("Systems"):WaitForChild("Render")
const RasterizerFolder = RenderRoot:WaitForChild("Rasterizer")

-- Libraries --
const RenderConfig = require(ConfigsFolder:WaitForChild("RenderConfig"))
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const RenderingRep = require(RenderRoot:WaitForChild("RenderingRep"))
const Rasterizer = require(RasterizerFolder)
const RasterInfoBuffer = Rasterizer.InfoBuffer
const BufferHelper = require(RasterizerFolder:WaitForChild("BufferHelper"))
const RenderWorkerGateway = require(RasterizerFolder:WaitForChild("RenderWorkerGateway"))
const WorkerItemOrganizer = require(RasterizerFolder:WaitForChild("WorkerItemOrganizer"))
const WorkerPartitionHelper = require(RasterizerFolder:WaitForChild("WorkerPartitionHelper"))
const Culling = require(RenderRoot:WaitForChild("Culling"))
const RenderMath = require(RenderRoot:WaitForChild("Geometry"):WaitForChild("RenderMath"))
const VerticeFile = require(RenderRoot:WaitForChild("Geometry"):WaitForChild("Vertice"):WaitForChild("VerticeFile"))
const Shadows = require(RenderRoot:WaitForChild("Shadows"))
const WorkerPrepHelper = require(RenderRoot:WaitForChild("Worker"):WaitForChild("WorkerPrepHelper"))

-- Configs --
const DEFAULT_WIDTH, DEFAULT_HEIGHT = RenderConfig.RenderWidth :: number, RenderConfig.RenderHeight :: number
const ACTOR_COUNT = RenderConfig.ActorCount :: number
const UNTEXTURED_STRIDE = RenderConfig.UntexturedBufferLayoutSize :: number
const TEXTURED_STRIDE = RenderConfig.RenderBufferLayoutSize :: number
const STAGED_CAP = math.max(
	RenderConfig.MinRenderStagedCapacity,
	DEFAULT_WIDTH * DEFAULT_HEIGHT * RenderConfig.WorkerBufferMultiplier // TEXTURED_STRIDE
) :: number
const CLIP_SCRATCH_BYTES = (RenderConfig.MaxClipPolygonVertices * 24) :: number

-- Buffers
const EmptyBuf = buffer.create(0) :: buffer

-- Tables --
local RendererCallbackHelper = {}

-- Local Functions --
local function ScatterShadowChunks(PrepState: any, ShadowChunkCount: number, Height: number, WorkerCount: number)
	const ScatterReq = PrepState.ScatterReq
	ScatterReq.ChunkCount, ScatterReq.ActiveHeight, ScatterReq.WorkerCount = ShadowChunkCount, Height, WorkerCount
	WorkerPartitionHelper.ScatterDualChunksToWorkers(ScatterReq)
end

local function RunColdStartCullAndShadows(
	PrepState: any, SceneStorage: EcsTypes.EcsStorageTable, SceneCount: number,
	Cam: any, ClockTime: number, Height: number, WorkerCount: number
): (number, number)
	debug.profilebegin("Prep_Cull")
	const _, PackedCount, RawVisibleCount = Culling.Execute(PrepState, SceneStorage, SceneCount)
	debug.profileend()

	local ShadowChunkCount = 0 :: number
	if WorkerCount > 0 and PrepState.CullBvh ~= nil and RawVisibleCount > 0 then
		debug.profilebegin("Prep_Shadows")
		PrepState.StageOutput.UntexCount, PrepState.StageOutput.TexCount = 0, 0
		Shadows.Stage(
			PrepState.CullBvh, SceneStorage, RawVisibleCount,
			Cam, PrepState.StageScratch, PrepState.StageOutput, ClockTime
		)
		const ShadowTris = PrepState.StageOutput.UntexCount :: number
		if ShadowTris > 0 then
			PrepState.ChunkUntexTris[1], PrepState.ChunkUntexBounds[1], PrepState.ChunkUntexCounts[1] =
				PrepState.StageOutput.UntexTris, PrepState.StageOutput.UntexBounds, ShadowTris
			PrepState.ChunkTexTris[1], PrepState.ChunkTexBounds[1], PrepState.ChunkTexCounts[1] =
				PrepState.StageOutput.TexTris, PrepState.StageOutput.TexBounds, 0
			ShadowChunkCount = 1
		end
		debug.profileend()
	end
	if ShadowChunkCount > 0 then
		ScatterShadowChunks(PrepState, ShadowChunkCount, Height, WorkerCount)
	end
	return PackedCount, ShadowChunkCount
end

-- Functions --
-- ============================================================================
-- 1. PREP WORKER STATE & SCENE SYNC
-- ============================================================================

--[=[
	Creates isolated pure-buffer state for the parallel `RenderPrepWorker` Actor.
	@param AllowParallelOverlap boolean? -- Enables `task.synchronize` inside `RenderPrepWorker`.
	@return { [string]: any } -- Preallocated prep-worker state.
]=]
function RendererCallbackHelper.CreatePrepState(AllowParallelOverlap: boolean?): { [string]: any }
	const MaxChunks = ACTOR_COUNT + 1 :: number
	const RowWorkDiff, RowToWorker = buffer.create((DEFAULT_HEIGHT + 1) * 4), buffer.create(DEFAULT_HEIGHT)
	const ChunkUntexTris, ChunkUntexBounds, ChunkUntexCounts = {} :: { buffer }, {} :: { buffer }, table.create(MaxChunks, 0) :: { number }
	const ChunkTexTris, ChunkTexBounds, ChunkTexCounts = {} :: { buffer }, {} :: { buffer }, table.create(MaxChunks, 0) :: { number }
	const WorkerUntexSlices, WorkerTexSlices = {} :: { buffer }, {} :: { buffer }
	const WorkerUntexBytes, WorkerTexBytes = table.create(ACTOR_COUNT, 0) :: { number }, table.create(ACTOR_COUNT, 0) :: { number }
	return {
		AllowParallelOverlap = (AllowParallelOverlap == true),
		UsedWorkerPrepChunks = false,
		WorkerMerge = WorkerPrepHelper.CreateMergeState(ACTOR_COUNT),
		SceneStorage = nil, SceneCount = 0, SceneEpoch = -1, CurrentFrame = 0, LastWidth = 0, LastHeight = 0,
		ActiveFrameWidth = DEFAULT_WIDTH, ActiveFrameHeight = DEFAULT_HEIGHT, ActiveClockTime = 12,
		CullBvh = nil, CameraFrame = {}, UseIndexedStage = false, SortedIds = nil, SubScratch = nil,
		BandStarts = table.create(ACTOR_COUNT, 0), BandEnds = table.create(ACTOR_COUNT, 0),
		WorkerBandWeights = table.create(ACTOR_COUNT, 1 / ACTOR_COUNT),
		ChunkUntexTris = ChunkUntexTris, ChunkUntexBounds = ChunkUntexBounds, ChunkUntexCounts = ChunkUntexCounts,
		ChunkTexTris = ChunkTexTris, ChunkTexBounds = ChunkTexBounds, ChunkTexCounts = ChunkTexCounts,
		WorkerUntexSlices = WorkerUntexSlices, WorkerUntexBytes = WorkerUntexBytes,
		WorkerTexSlices = WorkerTexSlices, WorkerTexBytes = WorkerTexBytes,
		RowWorkDiff = RowWorkDiff, CumulativeWork = buffer.create(DEFAULT_HEIGHT * 4), RowToWorker = RowToWorker,
		RasterInfo = RasterInfoBuffer.Create(DEFAULT_HEIGHT),
		ScatterReq = {
			ChunkUntexTris = ChunkUntexTris, ChunkUntexBounds = ChunkUntexBounds, ChunkUntexCounts = ChunkUntexCounts,
			ChunkTexTris = ChunkTexTris, ChunkTexBounds = ChunkTexBounds, ChunkTexCounts = ChunkTexCounts,
			ChunkCount = 0, RowToWorker = RowToWorker, ActiveHeight = DEFAULT_HEIGHT, WorkerCount = ACTOR_COUNT,
			OutUntexSlices = WorkerUntexSlices, OutUntexBytes = WorkerUntexBytes, OutTexSlices = WorkerTexSlices, OutTexBytes = WorkerTexBytes,
		},
		StageScratch = {
			ScreenVertices = buffer.create(VerticeFile.MaxShapeVertices * 12),
			ProjectedShapeVerts = buffer.create(VerticeFile.MaxShapeVertices * 12),
			ProjectedVertices = buffer.create(CLIP_SCRATCH_BYTES), ClipBufferA = buffer.create(CLIP_SCRATCH_BYTES), ClipBufferB = buffer.create(CLIP_SCRATCH_BYTES),
		},
		StageOutput = {
			UntexTris = buffer.create(STAGED_CAP * UNTEXTURED_STRIDE), UntexBounds = buffer.create(STAGED_CAP * 4),
			UntexCount = 0, MaxUntex = STAGED_CAP, TexTris = buffer.create(STAGED_CAP * TEXTURED_STRIDE),
			TexBounds = buffer.create(STAGED_CAP * 4), TexCount = 0, MaxTex = STAGED_CAP, RowWorkDiff = RowWorkDiff,
		},
	}
end

--[=[
	Updates the `RenderPrepWorker` scene buffers in place while preserving table identity per `Epoch`.
	@param PrepState any -- Prep worker state table.
	@param Pos buffer -- Position component buffer.
	@param Size buffer -- Size component buffer.
	@param Dir buffer -- Direction component buffer.
	@param Vis buffer -- Visual component buffer.
	@param Prop buffer -- Settings component buffer.
	@param Ver buffer? -- Optional entity version buffer.
	@param Count number -- Active scene entity count.
	@param Rev number? -- Optional storage mutation revision.
	@param Epoch number -- Monotonic storage identity epoch.
]=]
function RendererCallbackHelper.ApplyPrepScene(
	PrepState: any, Pos: buffer, Size: buffer, Dir: buffer, Vis: buffer, Prop: buffer,
	Ver: buffer?, Count: number, Rev: number?, Epoch: number
)
	local Storage = PrepState.SceneStorage
	if Storage == nil or Epoch ~= PrepState.SceneEpoch then
		Storage = { Position = Pos, Size = Size, Direction = Dir, Visual = Vis, Settings = Prop, Orientation = EmptyBuf }
		PrepState.SceneStorage, PrepState.SceneEpoch = Storage, Epoch
		WorkerPrepHelper.ClearMergeState(PrepState.WorkerMerge)
	else
		Storage.Position, Storage.Size, Storage.Direction, Storage.Visual, Storage.Settings = Pos, Size, Dir, Vis, Prop
		if Count <= 0 then
			WorkerPrepHelper.ClearMergeState(PrepState.WorkerMerge)
		end
	end
	Storage.VersionBuffer, Storage.MutationRevision, PrepState.SceneCount = Ver, Rev, Count
end

-- ============================================================================
-- 2. ALL-ACTOR MERGED PREP & ORGANIZE DISPATCH
-- ============================================================================

--[=[
	Partitions Y-bands from `RasterInfoBuffer`, merges last frame's sharded `Worker_PrepCull`
	and `Worker_PrepShadows` chunks returned by all `RenderWorker` Actors, scatters shadow chunks,
	runs `Prep_OrganizeItems`, and dispatches `WorkerActors` immediately. Falls back to cold-start
	culling/shadows only on frame 1 or after storage epoch resets.
	@param PrepState any -- Prep worker state table.
	@param WorkerActors { Actor } -- Parallel worker Actor list.
	@param FrameId number -- Monotonic frame identifier.
	@param CamBuf buffer -- Packed camera & band-weight buffer.
	@param SpriteSlice buffer -- Staged billboard sprite slice.
	@param SpriteCount number -- Number of staged sprites.
	@param ResetDirty boolean? -- Resets historical raster info and worker merge cache on timeout recovery.
]=]
function RendererCallbackHelper.RunPrepFrame(
	PrepState: any, WorkerActors: { Actor }, FrameId: number, CamBuf: buffer,
	SpriteSlice: buffer, SpriteCount: number, ResetDirty: boolean?
)
	const PrepStart, WorkerCount = os.clock() :: number, #WorkerActors :: number
	const AllowParallel = (PrepState.AllowParallelOverlap == true) :: boolean
	const Cam = PrepState.CameraFrame
	const ClockTime = RenderMath.UnpackCameraFrame(CamBuf, Cam, PrepState.WorkerBandWeights, WorkerCount) :: number
	const Width, Height = Cam.Width :: number, Cam.Height :: number
	PrepState.CurrentFrame, PrepState.ActiveClockTime = FrameId, ClockTime
	PrepState.ActiveFrameWidth, PrepState.ActiveFrameHeight = Width, Height

	if ResetDirty or Width ~= PrepState.LastWidth or Height ~= PrepState.LastHeight then
		PrepState.LastWidth, PrepState.LastHeight = Width, Height
		RasterInfoBuffer.Reset(PrepState.RasterInfo, Height)
		if ResetDirty then
			WorkerPrepHelper.ClearMergeState(PrepState.WorkerMerge)
		end
	end

	debug.profilebegin("Prep_PartitionFromInfo")
	WorkerItemOrganizer.PartitionBandsFromInfo(
		PrepState.RasterInfo, PrepState.CumulativeWork, PrepState.RowToWorker, PrepState.RowWorkDiff,
		Height, WorkerCount, PrepState.BandStarts, PrepState.BandEnds, PrepState.WorkerBandWeights
	)
	debug.profileend()

	const SceneStorage, SceneCount, CaptureEpoch =
		PrepState.SceneStorage :: EcsTypes.EcsStorageTable?, PrepState.SceneCount :: number, PrepState.SceneEpoch :: number
	if SceneStorage == nil or SceneCount <= 0 then
		PrepState.UsedWorkerPrepChunks = false
		WorkerPrepHelper.ClearMergeState(PrepState.WorkerMerge)
		RasterInfoBuffer.Reset(PrepState.RasterInfo, Height)
		RenderWorkerGateway.OrganizeItems(WorkerCount, SceneStorage :: EcsTypes.EcsStorageTable, 0, nil, nil, Cam, PrepState.RowToWorker, Height)
		const GatherElapsed = os.clock() - PrepStart :: number
		if AllowParallel then task.synchronize() end
		RenderWorkerGateway.SendOrganizedBands(WorkerActors, CamBuf, nil, nil, PrepState.BandStarts, PrepState.BandEnds, Width, Height, SpriteSlice, SpriteCount, FrameId, GatherElapsed)
		return
	end

	debug.profilebegin("Prep_MergeWorkerChunks")
	const HasWorkerData, MergedIds, MergedCount, MergedSub, MergedShadowChunks = WorkerPrepHelper.MergeChunks(
		PrepState.WorkerMerge, CaptureEpoch, Width, Height,
		PrepState.ChunkUntexTris, PrepState.ChunkUntexBounds, PrepState.ChunkUntexCounts,
		PrepState.ChunkTexTris, PrepState.ChunkTexBounds, PrepState.ChunkTexCounts
	)
	debug.profileend()

	local PackedCount, ShadowChunkCount = MergedCount, MergedShadowChunks
	local ActiveIds: buffer?, ActiveSub: any? = MergedIds, MergedSub
	if HasWorkerData and not ResetDirty then
		PrepState.UsedWorkerPrepChunks = true
		if ShadowChunkCount > 0 and WorkerCount > 0 then ScatterShadowChunks(PrepState, ShadowChunkCount, Height, WorkerCount) end
	else
		PrepState.UsedWorkerPrepChunks = false
		PackedCount, ShadowChunkCount = RunColdStartCullAndShadows(PrepState, SceneStorage, SceneCount, Cam, ClockTime, Height, WorkerCount)
		ActiveIds = if PrepState.UseIndexedStage then PrepState.SortedIds else nil
		ActiveSub = if PrepState.UseIndexedStage then PrepState.SubScratch else nil
	end

	if PackedCount > 0 then
		debug.profilebegin("Prep_OrganizeItems")
		RenderWorkerGateway.OrganizeItems(WorkerCount, SceneStorage, PackedCount, ActiveIds, ActiveSub, Cam, PrepState.RowToWorker, Height)
		debug.profileend()
	else
		if SpriteCount <= 0 and ShadowChunkCount <= 0 then RasterInfoBuffer.Reset(PrepState.RasterInfo, Height) end
		RenderWorkerGateway.OrganizeItems(WorkerCount, SceneStorage, 0, nil, nil, Cam, PrepState.RowToWorker, Height)
	end

	const GatherElapsed = os.clock() - PrepStart :: number
	if AllowParallel then task.synchronize() end
	debug.profilebegin("Prep_SendOrganizedBands")
	RenderWorkerGateway.SendOrganizedBands(
		WorkerActors, CamBuf,
		if ShadowChunkCount > 0 then PrepState.WorkerUntexSlices else nil,
		if ShadowChunkCount > 0 then PrepState.WorkerUntexBytes else nil,
		PrepState.BandStarts, PrepState.BandEnds, Width, Height, SpriteSlice, SpriteCount, FrameId, GatherElapsed
	)
	debug.profileend()
end

--[=[
	Stores a completed worker Actor's raster info slice and its sharded `Worker_PrepCull`
	and `Worker_PrepShadows` output for the next frame's `Prep_OrganizeItems`.
	@param PrepState any -- Prep worker state table.
	@param FrameId number -- Frame identifier that produced this chunk.
	@param WorkerIdx number -- 1-based worker Actor index.
	@param BandStartY number -- Inclusive band start scanline.
	@param BandEndY number -- Inclusive band end scanline.
	@param BandInfoSlice buffer? -- Optional per-row raster cost slice.
	@param Ids buffer -- Compact sorted `u32` entity key slice.
	@param Depths buffer -- Compact sorted `f32` front-depth slice.
	@param CullCount number -- Number of entries in `Ids`.
	@param SubPos buffer -- Compact virtual sub-cell positions slice.
	@param SubSize buffer -- Compact virtual sub-cell sizes slice.
	@param SubParents buffer -- Compact virtual sub-cell parent indices slice.
	@param SubCount number -- Number of virtual sub-cells in this chunk.
	@param ShadowTris buffer -- Compact untextured shadow triangles slice.
	@param ShadowBounds buffer -- Compact shadow scanline bounds slice.
	@param ShadowCount number -- Number of shadow triangles in this chunk.
	@param Width number -- Frame width at which shadows were projected.
	@param Height number -- Frame height at which shadows were projected.
	@param Epoch number -- Storage identity epoch for this chunk.
]=]
function RendererCallbackHelper.RunPrepWorkerChunk(
	PrepState: any, FrameId: number, WorkerIdx: number, BandStartY: number, BandEndY: number, BandInfoSlice: buffer?,
	Ids: buffer, Depths: buffer, CullCount: number,
	SubPos: buffer, SubSize: buffer, SubParents: buffer, SubCount: number,
	ShadowTris: buffer, ShadowBounds: buffer, ShadowCount: number,
	Width: number, Height: number, Epoch: number
)
	if BandInfoSlice ~= nil and BandStartY <= BandEndY then
		RasterInfoBuffer.ApplyBandSlice(PrepState.RasterInfo, BandStartY, BandEndY, BandInfoSlice, FrameId)
	end
	WorkerPrepHelper.StoreWorkerChunk(
		PrepState.WorkerMerge, FrameId, WorkerIdx, Ids, Depths, CullCount,
		SubPos, SubSize, SubParents, SubCount, ShadowTris, ShadowBounds, ShadowCount, Width, Height, Epoch
	)
end

--[=[
	Stores a completed worker band's raster info slice into `PrepState.RasterInfo` for the next frame.
	@param PrepState any -- Prep worker state table.
	@param FrameId number -- Monotonic frame identifier.
	@param BandStartY number -- Inclusive band start scanline.
	@param BandEndY number -- Inclusive band end scanline.
	@param BandInfoSlice buffer -- Completed worker `u32` per-row cost slice.
]=]
function RendererCallbackHelper.RunPrepRasterInfo(
	PrepState: any, FrameId: number, BandStartY: number, BandEndY: number, BandInfoSlice: buffer
)
	RasterInfoBuffer.ApplyBandSlice(PrepState.RasterInfo, BandStartY, BandEndY, BandInfoSlice, FrameId)
end

-- ============================================================================
-- 3. MAIN-THREAD BAND COMPLETION
-- ============================================================================

--[=[
	Receives completed rasterized Y-bands from parallel `Actor` workers, updates
	`Self.RasterInfo`, adapts worker band weights, and finalizes the frame.
	@param Self any -- Renderer instance state.
	@param FrameId number -- Monotonic frame identifier.
	@param WorkerCpuTime number -- Worker rasterization CPU seconds.
	@param UploadCpuTime number -- `EditableImage` upload CPU seconds.
	@param WorkerIdx number -- 1-based worker index.
	@param BandStartY number? -- Optional inclusive band start scanline.
	@param BandEndY number? -- Optional inclusive band end scanline.
	@param BandInfoSlice buffer? -- Optional per-row raster info slice.
	@param StageElapsed number? -- Optional worker stage CPU seconds.
	@param TriCount number? -- Optional worker staged triangle count.
	@param GatherElapsed number? -- Optional pre-parallel cull + organize CPU seconds.
]=]
function RendererCallbackHelper.OnBandReturned(
	Self: any, FrameId: number, WorkerCpuTime: number, UploadCpuTime: number, WorkerIdx: number,
	BandStartY: number?, BandEndY: number?, BandInfoSlice: buffer?,
	StageElapsed: number?, TriCount: number?, GatherElapsed: number?
)
	if FrameId ~= Self.CurrentFrame then return end
	if Self.RasterInfo ~= nil and BandStartY ~= nil and BandEndY ~= nil and BandInfoSlice ~= nil then
		RasterInfoBuffer.ApplyBandSlice(Self.RasterInfo, BandStartY, BandEndY, BandInfoSlice, FrameId)
	end
	if StageElapsed ~= nil and StageElapsed > Self.MaxStageCpuTime then Self.MaxStageCpuTime = StageElapsed end
	if TriCount ~= nil and TriCount > 0 then Self.LastStagedTriangleCount += TriCount end
	if GatherElapsed ~= nil and GatherElapsed > Self.LastGatherCpuTime then Self.LastGatherCpuTime = GatherElapsed end
	if WorkerCpuTime > Self.MaxWorkerCpuTime then Self.MaxWorkerCpuTime = WorkerCpuTime end
	if WorkerIdx >= 1 and WorkerIdx <= Self.ExpectedWorkers then Self.WorkerRasterCpuTimes[WorkerIdx] = WorkerCpuTime end
	Self.UploadCpuTime += UploadCpuTime
	Self.Received += 1
	if Self.Received < Self.ExpectedWorkers then return end

	RenderingRep.UpdateParallelBalance(Self)
	Self.QuadRenderer.LastCompositedFrame = Self.CurrentFrame
	if Self.OnFrameComplete then Self.OnFrameComplete(Self) end
	BufferHelper.SyncImageLabelRect(Self)
	Self.Received, Self.FrameInFlight = 0, false
	if Self.OnControllerFeedback then
		Self.OnControllerFeedback(
			Self.LastGatherCpuTime + Self.MaxStageCpuTime + Self.MaxWorkerCpuTime + Self.UploadCpuTime
		)
	end
end

return RendererCallbackHelper
