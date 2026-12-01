--!strict
--!native
--!optimize 2

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Imports --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const ConfigsFolder = SharedFolder:WaitForChild("Configs")
const RenderRoot = SharedFolder:WaitForChild("Systems"):WaitForChild("Render")

const RenderConfig = require(ConfigsFolder:WaitForChild("RenderConfig"))
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const RenderingRep = require(RenderRoot:WaitForChild("RenderingRep"))
const BufferHelper = require(RenderRoot:WaitForChild("Rasterizer"):WaitForChild("BufferHelper"))
const RenderWorkerGateway = require(RenderRoot:WaitForChild("Rasterizer"):WaitForChild("RenderWorkerGateway"))
const WorkerPartitionHelper = require(RenderRoot:WaitForChild("Rasterizer"):WaitForChild("WorkerPartitionHelper"))
const Culling = require(RenderRoot:WaitForChild("Culling"))
const Geometry = require(RenderRoot:WaitForChild("Geometry"))
const RenderMath = require(RenderRoot:WaitForChild("Geometry"):WaitForChild("RenderMath"))
const VerticeFile = require(RenderRoot:WaitForChild("Geometry"):WaitForChild("Vertice"):WaitForChild("VerticeFile"))
const Shadows = require(RenderRoot:WaitForChild("Shadows"))
const QuadRendererHelper = require(RenderRoot:WaitForChild("QuadRenderer"):WaitForChild("QuadRendererHelper"))

-- Settings --
const DEFAULT_WIDTH, DEFAULT_HEIGHT = RenderConfig.RenderWidth :: number, RenderConfig.RenderHeight :: number
const ACTOR_COUNT = RenderConfig.ActorCount :: number
const UNTEXTURED_STRIDE, TEXTURED_STRIDE = RenderConfig.UntexturedBufferLayoutSize :: number, RenderConfig.RenderBufferLayoutSize :: number
const PARALLEL_STAGE_THRESHOLD = RenderConfig.ParallelStageEntityThreshold :: number
const STAGED_CAP = math.max(
	RenderConfig.MinRenderStagedCapacity,
	DEFAULT_WIDTH * DEFAULT_HEIGHT * RenderConfig.WorkerBufferMultiplier // TEXTURED_STRIDE
) :: number
const CLIP_SCRATCH_BYTES = (RenderConfig.MaxClipPolygonVertices * 24) :: number
const SPRITE_STRIDE = QuadRendererHelper.SpriteStride :: number
const EmptyBuf = buffer.create(0) :: buffer

local RendererCallbackHelper = {}

-- Functions --

local function recordSpriteRowWork(RowWorkDiff: buffer, SpriteSlice: buffer, SpriteCount: number)
	if SpriteCount <= 0 then return end
	const MaxBytes = buffer.len(SpriteSlice) :: number
	for i = 0, SpriteCount - 1 do
		const Off = i * SPRITE_STRIDE :: number
		if Off + SPRITE_STRIDE > MaxBytes then break end
		WorkerPartitionHelper.RecordTriangleRowWork(
			RowWorkDiff, buffer.readi16(SpriteSlice, Off + 4), buffer.readi16(SpriteSlice, Off + 6),
			buffer.readi16(SpriteSlice, Off + 8), buffer.readi16(SpriteSlice, Off + 10), buffer.readu16(SpriteSlice, Off + 28)
		)
	end
end

local function mergeChunkAndOrganize(
	Self: any, WorkerCount: number, ChunkIdx: number, UntexTris: buffer, UntexBounds: buffer, UntexCount: number,
	TexTris: buffer, TexBounds: buffer, TexCount: number, ChunkRowDiff: buffer, StageElapsed: number,
	MinRow: number?, MaxRow: number?, ClockTimeOverride: number?
): boolean
	if StageElapsed > Self.MaxStageCpuTime then Self.MaxStageCpuTime = StageElapsed end
	if Self.WorkerStageCpuTimes ~= nil and ChunkIdx >= 1 and ChunkIdx <= Self.ExpectedStageChunks then
		Self.WorkerStageCpuTimes[ChunkIdx] = StageElapsed
	end
	Self.ChunkUntexTris[ChunkIdx], Self.ChunkUntexBounds[ChunkIdx], Self.ChunkUntexCounts[ChunkIdx] = UntexTris, UntexBounds, UntexCount
	Self.ChunkTexTris[ChunkIdx], Self.ChunkTexBounds[ChunkIdx], Self.ChunkTexCounts[ChunkIdx] = TexTris, TexBounds, TexCount
	Self.LastStagedTriangleCount += UntexCount + TexCount

	debug.profilebegin("Prep_MergeChunk")
	const MergeStart = os.clock() :: number
	const ActiveHeight = Self.ActiveFrameHeight :: number
	const MasterDiff = Self.RowWorkDiff :: buffer
	const StartRow = if MinRow ~= nil then math.max(0, MinRow) else 0 :: number
	const EndRow = if MaxRow ~= nil then math.min(ActiveHeight, MaxRow) else ActiveHeight :: number
	for Off = StartRow * 4, EndRow * 4, 4 do
		buffer.writei32(MasterDiff, Off, buffer.readi32(MasterDiff, Off) + buffer.readi32(ChunkRowDiff, Off))
	end
	Self.LastGatherCpuTime += os.clock() - MergeStart
	debug.profileend()

	Self.StagedReceived += 1
	if Self.StagedReceived < Self.ExpectedStageChunks then return false end
	RenderingRep.UpdateStageBalance(Self)

	const DispatchStart = os.clock() :: number
	local TotalChunks, ShadowTris = Self.ExpectedStageChunks :: number, 0 :: number
	if Self.PreStagedShadowDone then
		Self.PreStagedShadowDone = false
		ShadowTris = Self.PreStagedShadowCount :: number
	else
		const SceneStorage, RawVis = Self.ActiveSceneStorage :: EcsTypes.EcsStorageTable?, Self.RawVisibleCount :: number
		if Self.CullBvh ~= nil and SceneStorage ~= nil and RawVis > 0 then
			debug.profilebegin("Prep_Shadows")
			Self.StageOutput.UntexCount, Self.StageOutput.TexCount = 0, 0
			Shadows.Stage(Self.CullBvh, SceneStorage, RawVis, Self.CameraFrame, Self.StageScratch, Self.StageOutput, ClockTimeOverride)
			ShadowTris = Self.StageOutput.UntexCount :: number
			debug.profileend()
		end
	end
	if ShadowTris > 0 then
		TotalChunks += 1
		Self.ChunkUntexTris[TotalChunks], Self.ChunkUntexBounds[TotalChunks], Self.ChunkUntexCounts[TotalChunks] =
			Self.StageOutput.UntexTris, Self.StageOutput.UntexBounds, ShadowTris
		Self.ChunkTexTris[TotalChunks], Self.ChunkTexBounds[TotalChunks], Self.ChunkTexCounts[TotalChunks] =
			Self.StageOutput.TexTris, Self.StageOutput.TexBounds, 0
		Self.LastStagedTriangleCount += ShadowTris
	end

	debug.profilebegin("Prep_Organize")
	RenderingRep.OrganizeForParallelism(Self, TotalChunks, ActiveHeight, WorkerCount)
	debug.profileend()
	Self.LastGatherCpuTime += os.clock() - DispatchStart
	return true
end

--[=[
	Creates isolated pure-buffer state for the parallel `RenderPrepWorker` Actor.
]=]
function RendererCallbackHelper.CreatePrepState(): { [string]: any }
	const MaxChunks = ACTOR_COUNT + 1 :: number
	const RowWorkDiff, RowToWorker = buffer.create((DEFAULT_HEIGHT + 1) * 4), buffer.create(DEFAULT_HEIGHT)
	const HistRowWorkDiff = buffer.create((DEFAULT_HEIGHT + 1) * 4)
	const BandMetaBuf = buffer.create(4 + RenderConfig.MaxWorkerSlots * 4 + DEFAULT_HEIGHT)
	const ChunkUntexTris, ChunkUntexBounds, ChunkUntexCounts = {} :: { buffer }, {} :: { buffer }, table.create(MaxChunks, 0) :: { number }
	const ChunkTexTris, ChunkTexBounds, ChunkTexCounts = {} :: { buffer }, {} :: { buffer }, table.create(MaxChunks, 0) :: { number }
	const WorkerUntexSlices, WorkerTexSlices = {} :: { buffer }, {} :: { buffer }
	const WorkerUntexBytes, WorkerTexBytes = table.create(ACTOR_COUNT, 0) :: { number }, table.create(ACTOR_COUNT, 0) :: { number }
	return {
		SceneStorage = nil, SceneCount = 0, SceneEpoch = -1, CurrentFrame = 0, LastWidth = 0, LastHeight = 0,
		ActiveFrameWidth = DEFAULT_WIDTH, ActiveFrameHeight = DEFAULT_HEIGHT, PrevDirtyMinY = 0, PrevDirtyMaxY = DEFAULT_HEIGHT - 1,
		StagedReceived = 0, ExpectedStageChunks = 0, LastGatherCpuTime = 0, MaxStageCpuTime = 0, LastStagedTriangleCount = 0,
		RawVisibleCount = 0, ActiveSceneStorage = nil, ActiveClockTime = 12, PreStagedShadowDone = false,
		PreStagedShadowCount = 0, ActiveSpriteSlice = EmptyBuf, ActiveSpriteCount = 0,
		HistRowWorkDiff = HistRowWorkDiff, BandMetaBuf = BandMetaBuf,
		HistFrameId = 0, HistReceived = 0, HistExpected = 0, HistMaxStage = 0, HistTris = 0,
		CullBvh = nil, CameraFrame = {}, UseIndexedStage = false, SortedIds = nil, SubScratch = nil,
		BandStarts = table.create(ACTOR_COUNT, 0), BandEnds = table.create(ACTOR_COUNT, 0),
		WorkerBandWeights = table.create(ACTOR_COUNT, 1 / ACTOR_COUNT),
		WorkerStageWeights = table.create(ACTOR_COUNT, 1 / ACTOR_COUNT), WorkerStageCpuTimes = table.create(ACTOR_COUNT, 0),
		ChunkUntexTris = ChunkUntexTris, ChunkUntexBounds = ChunkUntexBounds, ChunkUntexCounts = ChunkUntexCounts,
		ChunkTexTris = ChunkTexTris, ChunkTexBounds = ChunkTexBounds, ChunkTexCounts = ChunkTexCounts,
		WorkerUntexSlices = WorkerUntexSlices, WorkerUntexBytes = WorkerUntexBytes,
		WorkerTexSlices = WorkerTexSlices, WorkerTexBytes = WorkerTexBytes,
		RowWorkDiff = RowWorkDiff, CumulativeWork = buffer.create(DEFAULT_HEIGHT * 4), RowToWorker = RowToWorker,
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
]=]
function RendererCallbackHelper.ApplyPrepScene(
	PrepState: any, Pos: buffer, Size: buffer, Dir: buffer, Vis: buffer, Prop: buffer,
	Ver: buffer?, Count: number, Rev: number?, Epoch: number
)
	local Storage = PrepState.SceneStorage
	if Storage == nil or Epoch ~= PrepState.SceneEpoch then
		Storage = { Position = Pos, Size = Size, Direction = Dir, Visual = Vis, Settings = Prop, Orientation = EmptyBuf }
		PrepState.SceneStorage, PrepState.SceneEpoch = Storage, Epoch
	else
		Storage.Position, Storage.Size, Storage.Direction, Storage.Visual, Storage.Settings = Pos, Size, Dir, Vis, Prop
	end
	Storage.VersionBuffer, Storage.MutationRevision, PrepState.SceneCount = Ver, Rev, Count
end

--[=[
	Executes parallel BVH culling, front-to-back sort, staging dispatch, and shadow overlap inside `RenderPrepWorker`.
]=]
function RendererCallbackHelper.RunPrepFrame(
	PrepState: any, WorkerActors: { Actor }, StageReturnEvent: BindableEvent, FrameId: number, CamBuf: buffer,
	SpriteSlice: buffer, SpriteCount: number, ResetDirty: boolean?
)
	const PrepStart, WorkerCount = os.clock() :: number, #WorkerActors :: number
	const Cam = PrepState.CameraFrame
	const ClockTime = RenderMath.UnpackCameraFrame(CamBuf, Cam, PrepState.WorkerBandWeights, WorkerCount) :: number
	const Width, Height = Cam.Width :: number, Cam.Height :: number
	PrepState.CurrentFrame, PrepState.ActiveClockTime = FrameId, ClockTime
	PrepState.ActiveFrameWidth, PrepState.ActiveFrameHeight = Width, Height
	PrepState.StagedReceived, PrepState.ExpectedStageChunks = 0, 0
	PrepState.LastGatherCpuTime, PrepState.MaxStageCpuTime, PrepState.LastStagedTriangleCount = 0, 0, 0
	PrepState.PreStagedShadowDone, PrepState.PreStagedShadowCount = false, 0
	PrepState.ActiveSpriteSlice, PrepState.ActiveSpriteCount = SpriteSlice, SpriteCount
	const ResChanged = (ResetDirty or Width ~= PrepState.LastWidth or Height ~= PrepState.LastHeight) :: boolean
	if ResChanged then
		PrepState.LastWidth, PrepState.LastHeight = Width, Height
		PrepState.PrevDirtyMinY, PrepState.PrevDirtyMaxY = 0, Height - 1
	end

	const SceneStorage, SceneCount = PrepState.SceneStorage :: EcsTypes.EcsStorageTable?, PrepState.SceneCount :: number
	local StageStorage, PackedCount, RawVisibleCount = SceneStorage, 0, 0
	if SceneStorage ~= nil and SceneCount > 0 then
		debug.profilebegin("Prep_Cull")
		StageStorage, PackedCount, RawVisibleCount = Culling.Execute(PrepState, SceneStorage, SceneCount)
		debug.profileend()
	end

	if PackedCount <= 0 and SpriteCount <= 0 then
		buffer.fill(PrepState.RowWorkDiff, 0, 0, (Height + 1) * 4)
		RenderingRep.OrganizeForParallelism(PrepState, 0, Height, WorkerCount)
		const GatherElapsed = os.clock() - PrepStart :: number
		task.synchronize()
		RenderWorkerGateway.DispatchTileBands(
			WorkerActors, PrepState.WorkerUntexSlices, PrepState.WorkerUntexBytes, PrepState.WorkerTexSlices, PrepState.WorkerTexBytes,
			PrepState.BandStarts, PrepState.BandEnds, FrameId, Width, Height, SpriteSlice, 0
		)
		StageReturnEvent:Fire(-1, FrameId, EmptyBuf, EmptyBuf, 0, EmptyBuf, EmptyBuf, 0, EmptyBuf, 0, GatherElapsed, 0)
		return
	end

	if PackedCount <= PARALLEL_STAGE_THRESHOLD then
		PrepState.StageOutput.RowWorkDiff = PrepState.RowWorkDiff
		buffer.fill(PrepState.RowWorkDiff, 0, 0, (Height + 1) * 4)
		recordSpriteRowWork(PrepState.RowWorkDiff, SpriteSlice, SpriteCount)
		debug.profilebegin("Prep_StageLocal")
		const UntexCount: number, TexCount: number =
			Geometry.Stage(PrepState, StageStorage :: EcsTypes.EcsStorageTable, SceneStorage :: EcsTypes.EcsStorageTable, PackedCount, RawVisibleCount, ClockTime)
		debug.profileend()
		PrepState.ChunkUntexTris[1], PrepState.ChunkUntexBounds[1], PrepState.ChunkUntexCounts[1] = PrepState.StageOutput.UntexTris, PrepState.StageOutput.UntexBounds, UntexCount
		PrepState.ChunkTexTris[1], PrepState.ChunkTexBounds[1], PrepState.ChunkTexCounts[1] = PrepState.StageOutput.TexTris, PrepState.StageOutput.TexBounds, TexCount
		debug.profilebegin("Prep_Organize")
		RenderingRep.OrganizeForParallelism(PrepState, 1, Height, WorkerCount)
		debug.profileend()
		const GatherElapsed = math.max(0, (os.clock() - PrepStart) - PrepState.MaxStageCpuTime) :: number
		task.synchronize()
		RenderWorkerGateway.DispatchTileBands(
			WorkerActors, PrepState.WorkerUntexSlices, PrepState.WorkerUntexBytes, PrepState.WorkerTexSlices, PrepState.WorkerTexBytes,
			PrepState.BandStarts, PrepState.BandEnds, FrameId, Width, Height, SpriteSlice, SpriteCount
		)
		StageReturnEvent:Fire(-1, FrameId, EmptyBuf, EmptyBuf, UntexCount + TexCount, EmptyBuf, EmptyBuf, 0, EmptyBuf, PrepState.MaxStageCpuTime, GatherElapsed, 0)
		return
	end

	debug.profilebegin("Prep_HistPartition")
	const HistDiff = PrepState.HistRowWorkDiff :: buffer
	if ResChanged then
		buffer.fill(HistDiff, 0, 0, (Height + 1) * 4)
	end
	WorkerPartitionHelper.PartitionWorkerBands(
		HistDiff, PrepState.CumulativeWork, PrepState.RowToWorker, Height, WorkerCount,
		PrepState.BandStarts, PrepState.BandEnds, PrepState.WorkerBandWeights, nil, nil, true
	)
	PrepState.PrevDirtyMinY, PrepState.PrevDirtyMaxY = 0, Height - 1
	const BandMetaBuf = PrepState.BandMetaBuf :: buffer
	buffer.writeu16(BandMetaBuf, 0, WorkerCount)
	buffer.writeu16(BandMetaBuf, 2, Height)
	for w = 1, WorkerCount do
		const Off = 4 + (w - 1) * 4 :: number
		buffer.writei16(BandMetaBuf, Off, PrepState.BandStarts[w])
		buffer.writei16(BandMetaBuf, Off + 2, PrepState.BandEnds[w])
	end
	buffer.copy(BandMetaBuf, 4 + WorkerCount * 4, PrepState.RowToWorker, 0, Height)
	recordSpriteRowWork(HistDiff, SpriteSlice, SpriteCount)
	debug.profileend()

	local ShadowTris = 0 :: number
	if WorkerCount > 0 and PrepState.CullBvh ~= nil and RawVisibleCount > 0 then
		debug.profilebegin("Prep_Shadows")
		PrepState.StageOutput.RowWorkDiff = HistDiff
		PrepState.StageOutput.UntexCount, PrepState.StageOutput.TexCount = 0, 0
		Shadows.Stage(
			PrepState.CullBvh, SceneStorage :: EcsTypes.EcsStorageTable, RawVisibleCount,
			Cam, PrepState.StageScratch, PrepState.StageOutput, ClockTime
		)
		ShadowTris = PrepState.StageOutput.UntexCount :: number
		if ShadowTris > 0 then
			PrepState.ChunkUntexTris[1], PrepState.ChunkUntexBounds[1], PrepState.ChunkUntexCounts[1] =
				PrepState.StageOutput.UntexTris, PrepState.StageOutput.UntexBounds, ShadowTris
			PrepState.ChunkTexTris[1], PrepState.ChunkTexBounds[1], PrepState.ChunkTexCounts[1] =
				PrepState.StageOutput.TexTris, PrepState.StageOutput.TexBounds, 0
			const ScatterReq = PrepState.ScatterReq
			ScatterReq.ChunkCount, ScatterReq.ActiveHeight, ScatterReq.WorkerCount = 1, Height, WorkerCount
			WorkerPartitionHelper.ScatterDualChunksToWorkers(ScatterReq)
		end
		debug.profileend()
	end

	debug.profilebegin("Prep_PackStageChunks")
	const Dispatched = RenderWorkerGateway.PackStageChunks(
		WorkerCount, StageStorage :: EcsTypes.EcsStorageTable, PackedCount,
		if PrepState.UseIndexedStage then PrepState.SortedIds else nil,
		if PrepState.UseIndexedStage then PrepState.SubScratch else nil, PrepState.WorkerStageWeights
	) :: number
	debug.profileend()

	PrepState.HistFrameId, PrepState.HistReceived, PrepState.HistExpected = FrameId, 0, Dispatched
	PrepState.HistMaxStage, PrepState.HistTris = 0, ShadowTris
	PrepState.LastGatherCpuTime = os.clock() - PrepStart
	task.synchronize()
	debug.profilebegin("Prep_SendStageChunks")
	RenderWorkerGateway.SendMeshStageChunks(
		WorkerActors, Dispatched, CamBuf, BandMetaBuf,
		if ShadowTris > 0 then PrepState.WorkerUntexSlices else nil,
		if ShadowTris > 0 then PrepState.WorkerUntexBytes else nil,
		PrepState.BandStarts, PrepState.BandEnds, SpriteSlice, SpriteCount, FrameId
	)
	debug.profileend()
end

--[=[
	Accumulates historical per-row work diffs from workers off the critical path for the next frame's band splits.
]=]
function RendererCallbackHelper.RunPrepHistDiff(
	PrepState: any, StageReturnEvent: BindableEvent, FrameId: number,
	ChunkRowDiff: buffer, MinRow: number, MaxRow: number, StageElapsed: number, TriCount: number
)
	if FrameId ~= PrepState.HistFrameId then return end
	debug.profilebegin("Prep_HistDiff")
	if StageElapsed > PrepState.HistMaxStage then PrepState.HistMaxStage = StageElapsed end
	PrepState.HistTris += TriCount
	const ActiveHeight = PrepState.ActiveFrameHeight :: number
	const HistDiff = PrepState.HistRowWorkDiff :: buffer
	const StartRow, EndRow = math.max(0, MinRow), math.min(ActiveHeight, MaxRow)
	for Off = StartRow * 4, EndRow * 4, 4 do
		buffer.writei32(HistDiff, Off, buffer.readi32(HistDiff, Off) + buffer.readi32(ChunkRowDiff, Off))
	end
	PrepState.HistReceived += 1
	debug.profileend()
	if PrepState.HistReceived < PrepState.HistExpected then return end
	task.synchronize()
	StageReturnEvent:Fire(
		-1, FrameId, EmptyBuf, EmptyBuf, PrepState.HistTris, EmptyBuf, EmptyBuf, 0, EmptyBuf,
		PrepState.HistMaxStage, PrepState.LastGatherCpuTime, 0
	)
end

--[=[
	Merges parallel stage chunks, organizes worker bands in parallel, and dispatches rasterization from `RenderPrepWorker`.
]=]
function RendererCallbackHelper.RunPrepStageReturn(
	PrepState: any, WorkerActors: { Actor }, StageReturnEvent: BindableEvent, ChunkIdx: number, FrameId: number,
	UntexTris: buffer, UntexBounds: buffer, UntexCount: number, TexTris: buffer, TexBounds: buffer, TexCount: number,
	ChunkRowDiff: buffer, StageElapsed: number, MinRow: number?, MaxRow: number?
)
	if FrameId ~= PrepState.CurrentFrame then return end
	if not mergeChunkAndOrganize(
		PrepState, #WorkerActors, ChunkIdx, UntexTris, UntexBounds, UntexCount,
		TexTris, TexBounds, TexCount, ChunkRowDiff, StageElapsed, MinRow, MaxRow, PrepState.ActiveClockTime
	) then return end
	task.synchronize()
	RenderWorkerGateway.DispatchTileBands(
		WorkerActors, PrepState.WorkerUntexSlices, PrepState.WorkerUntexBytes, PrepState.WorkerTexSlices, PrepState.WorkerTexBytes,
		PrepState.BandStarts, PrepState.BandEnds, FrameId,
		PrepState.ActiveFrameWidth, PrepState.ActiveFrameHeight, PrepState.ActiveSpriteSlice, PrepState.ActiveSpriteCount
	)
	StageReturnEvent:Fire(-1, FrameId, EmptyBuf, EmptyBuf, PrepState.LastStagedTriangleCount, EmptyBuf, EmptyBuf, 0, EmptyBuf, PrepState.MaxStageCpuTime, PrepState.LastGatherCpuTime, 0)
end

--[=[
	Receives staged triangle chunks (or prep stats when `ChunkIdx == -1`) on the main thread.
]=]
function RendererCallbackHelper.OnStageChunkReturned(
	Self: any, ChunkIdx: number, FrameId: number, UntexTris: buffer, UntexBounds: buffer, UntexCount: number,
	TexTris: buffer, TexBounds: buffer, TexCount: number, ChunkRowDiff: buffer, StageElapsed: number, MinRow: number?, MaxRow: number?
)
	if FrameId ~= Self.CurrentFrame then return end
	if ChunkIdx == -1 then
		Self.MaxStageCpuTime, Self.LastGatherCpuTime, Self.LastStagedTriangleCount = StageElapsed, MinRow or 0, UntexCount
		return
	end
	if mergeChunkAndOrganize(
		Self, #Self.WorkerActors, ChunkIdx, UntexTris, UntexBounds, UntexCount,
		TexTris, TexBounds, TexCount, ChunkRowDiff, StageElapsed, MinRow, MaxRow, nil
	) then
		RenderWorkerGateway.DispatchTileBands(
			Self.WorkerActors, Self.WorkerUntexSlices, Self.WorkerUntexBytes, Self.WorkerTexSlices, Self.WorkerTexBytes,
			Self.BandStarts, Self.BandEnds, FrameId, Self.ActiveFrameWidth, Self.ActiveFrameHeight, Self.ActiveSpriteSlice, Self.ActiveSpriteCount
		)
	end
end

--[=[
	Receives completed rasterized Y-bands from parallel `Actor` workers and finalizes the frame.
]=]
function RendererCallbackHelper.OnBandReturned(
	Self: any, FrameId: number, WorkerCpuTime: number, UploadCpuTime: number, WorkerIdx: number
)
	if FrameId ~= Self.CurrentFrame then return end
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
		Self.OnControllerFeedback(Self.LastGatherCpuTime + Self.MaxStageCpuTime + Self.MaxWorkerCpuTime + Self.UploadCpuTime)
	end
end

return RendererCallbackHelper
