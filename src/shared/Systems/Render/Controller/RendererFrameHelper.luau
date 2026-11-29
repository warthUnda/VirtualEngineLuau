--!strict
--!native
--!optimize 2

--[=[
	@class RendererFrameHelper
	Parallel worker dispatch, multi-chunk shadow merge, scanline band partitioning,
	and zero-copy band completion handling for `Renderer`.
]=]

const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const RenderEntityStageHelper = require(script.Parent:WaitForChild("RenderEntityStageHelper"))
const RenderWorkerGateway = require(script.Parent:WaitForChild("RenderWorkerGateway"))
const WorkerPartitionHelper = require(script.Parent:WaitForChild("WorkerPartitionHelper"))
const RendererSyncHelper = require(script.Parent:WaitForChild("RendererSyncHelper"))
const Shadows = require(script.Parent:WaitForChild("Shadows"))
const RenderPerfProbe = require(script.Parent:WaitForChild("RenderPerfProbe"))

local RendererFrameHelper = {}

--[=[
	Stages geometry + planar shadows on the main thread when visible count is below
	the parallel staging threshold, then partitions and dispatches parallel tile bands.
]=]
function RendererFrameHelper.DispatchLocalStageBands(
	Self: any,
	StageStorage: EcsTypes.EcsStorageTable,
	Storage: EcsTypes.EcsStorageTable,
	PackedCount: number,
	RawVisibleCount: number,
	SpriteSlice: buffer,
	SpriteCount: number,
	FrameId: number,
	Width: number,
	Height: number,
	ExpectedWorkers: number
)
	const StageStart = os.clock() :: number
	local UntexCount, TexCount = 0, 0
	if PackedCount > 0 then
		UntexCount, TexCount = RenderEntityStageHelper.StageEntitiesDual(
			StageStorage, Self.CameraFrame, Self.StageScratch, Self.StageOutput, PackedCount
		)
		if Self.CullBvh ~= nil and RawVisibleCount > 0 then
			Shadows.Stage(Self.CullBvh, Storage, RawVisibleCount, Self.CameraFrame, Self.StageScratch, Self.StageOutput)
			UntexCount = Self.StageOutput.UntexCount
		end
	else
		Self.StageOutput.UntexCount, Self.StageOutput.TexCount = 0, 0
	end
	Self.MaxStageCpuTime = os.clock() - StageStart
	Self.LastStagedTriangleCount = UntexCount + TexCount
	Self.ExpectedStageChunks = 1
	Self.ChunkUntexTris[1], Self.ChunkUntexBounds[1] = Self.StageOutput.UntexTris, Self.StageOutput.UntexBounds
	Self.ChunkUntexCounts[1] = UntexCount
	Self.ChunkTexTris[1], Self.ChunkTexBounds[1] = Self.StageOutput.TexTris, Self.StageOutput.TexBounds
	Self.ChunkTexCounts[1] = TexCount

	const DispatchStart = os.clock() :: number
	const BandStarts: { number }, BandEnds: { number } = Self.BandStarts, Self.BandEnds
	const CurMinY: number, CurMaxY: number = WorkerPartitionHelper.PartitionWorkerBands(
		Self.RowWorkDiff,
		Self.CumulativeWork,
		Self.RowToWorker,
		Height,
		ExpectedWorkers,
		BandStarts,
		BandEnds,
		Self.WorkerBandWeights,
		Self.PrevDirtyMinY,
		Self.PrevDirtyMaxY,
		true
	)
	Self.PrevDirtyMinY, Self.PrevDirtyMaxY = CurMinY, CurMaxY

	const ScatterReq = Self.ScatterReq
	ScatterReq.ChunkCount = 1
	ScatterReq.ActiveHeight = Height
	ScatterReq.WorkerCount = ExpectedWorkers
	WorkerPartitionHelper.ScatterDualChunksToWorkers(ScatterReq)

	RenderWorkerGateway.DispatchTileBands(
		Self.WorkerActors,
		Self.WorkerUntexSlices,
		Self.WorkerUntexBytes,
		Self.WorkerTexSlices,
		Self.WorkerTexBytes,
		BandStarts,
		BandEnds,
		FrameId,
		Width,
		Height,
		SpriteSlice,
		SpriteCount
	)
	Self.FrameInFlight = true
	Self.LastGatherCpuTime += os.clock() - DispatchStart
end

--[=[
	Collects parallel entity-staging chunks, appends planar shadows once all chunks
	arrive, partitions worker scanline bands, and dispatches tile + sprite bands.
]=]
function RendererFrameHelper.HandleStageChunkReturned(
	Self: any,
	ChunkIdx: number,
	FrameId: number,
	UntexTris: buffer,
	UntexBounds: buffer,
	UntexCount: number,
	TexTris: buffer,
	TexBounds: buffer,
	TexCount: number,
	ChunkRowDiff: buffer,
	StageElapsed: number
)
	if FrameId ~= Self.CurrentFrame then
		return
	end
	if StageElapsed > Self.MaxStageCpuTime then
		Self.MaxStageCpuTime = StageElapsed
	end

	Self.ChunkUntexTris[ChunkIdx], Self.ChunkUntexBounds[ChunkIdx] = UntexTris, UntexBounds
	Self.ChunkUntexCounts[ChunkIdx] = UntexCount
	Self.ChunkTexTris[ChunkIdx], Self.ChunkTexBounds[ChunkIdx] = TexTris, TexBounds
	Self.ChunkTexCounts[ChunkIdx] = TexCount
	Self.LastStagedTriangleCount += UntexCount + TexCount

	const MergeStart = os.clock() :: number
	const ActiveHeight = Self.ActiveFrameHeight :: number
	const MasterDiff = Self.RowWorkDiff :: buffer
	for RowY = 0, ActiveHeight do
		const Off = RowY * 4 :: number
		buffer.writei32(MasterDiff, Off, buffer.readi32(MasterDiff, Off) + buffer.readi32(ChunkRowDiff, Off))
	end
	Self.LastGatherCpuTime += os.clock() - MergeStart

	Self.StagedReceived += 1
	if Self.StagedReceived < Self.ExpectedStageChunks then
		return
	end

	const DispatchStart = os.clock() :: number
	local TotalChunks = Self.ExpectedStageChunks :: number
	const SceneStorage = Self.ActiveSceneStorage :: EcsTypes.EcsStorageTable?
	const RawVis = Self.RawVisibleCount :: number
	if Self.CullBvh ~= nil and SceneStorage ~= nil and RawVis > 0 then
		Self.StageOutput.UntexCount, Self.StageOutput.TexCount = 0, 0
		Shadows.Stage(Self.CullBvh, SceneStorage, RawVis, Self.CameraFrame, Self.StageScratch, Self.StageOutput)
		const ShadowTris = Self.StageOutput.UntexCount :: number
		if ShadowTris > 0 then
			TotalChunks += 1
			Self.ChunkUntexTris[TotalChunks], Self.ChunkUntexBounds[TotalChunks] =
				Self.StageOutput.UntexTris, Self.StageOutput.UntexBounds
			Self.ChunkUntexCounts[TotalChunks] = ShadowTris
			Self.ChunkTexTris[TotalChunks], Self.ChunkTexBounds[TotalChunks] =
				Self.StageOutput.TexTris, Self.StageOutput.TexBounds
			Self.ChunkTexCounts[TotalChunks] = 0
			Self.LastStagedTriangleCount += ShadowTris
		end
	end

	const WorkerActors = Self.WorkerActors
	const WorkerCount = #WorkerActors :: number
	const BandStarts: { number }, BandEnds: { number } = Self.BandStarts, Self.BandEnds
	const CurMinY: number, CurMaxY: number = WorkerPartitionHelper.PartitionWorkerBands(
		MasterDiff,
		Self.CumulativeWork,
		Self.RowToWorker,
		ActiveHeight,
		WorkerCount,
		BandStarts,
		BandEnds,
		Self.WorkerBandWeights,
		Self.PrevDirtyMinY,
		Self.PrevDirtyMaxY,
		true
	)
	Self.PrevDirtyMinY, Self.PrevDirtyMaxY = CurMinY, CurMaxY

	const ScatterReq = Self.ScatterReq
	ScatterReq.ChunkCount = TotalChunks
	ScatterReq.ActiveHeight = ActiveHeight
	ScatterReq.WorkerCount = WorkerCount
	WorkerPartitionHelper.ScatterDualChunksToWorkers(ScatterReq)

	RenderWorkerGateway.DispatchTileBands(
		WorkerActors,
		Self.WorkerUntexSlices,
		Self.WorkerUntexBytes,
		Self.WorkerTexSlices,
		Self.WorkerTexBytes,
		BandStarts,
		BandEnds,
		FrameId,
		Self.ActiveFrameWidth,
		ActiveHeight,
		Self.ActiveSpriteSlice,
		Self.ActiveSpriteCount
	)
	Self.LastGatherCpuTime += os.clock() - DispatchStart
end

--[=[
	Records per-worker CPU timings and finalizes the frame once all worker bands finish.
]=]
function RendererFrameHelper.HandleBandReturned(
	Self: any,
	FrameId: number,
	WorkerCpuTime: number,
	UploadCpuTime: number,
	BandStartY: number?,
	BandEndY: number?,
	WorkerIdx: number?,
	TileSecs: number?,
	SpriteSecs: number?,
	CacheHits: number?,
	CacheMisses: number?
)
	if FrameId ~= Self.CurrentFrame then
		return
	end
	RenderPerfProbe.RecordWorkerDetail(WorkerIdx, TileSecs, SpriteSecs, CacheHits, CacheMisses)
	if WorkerCpuTime > Self.MaxWorkerCpuTime then
		Self.MaxWorkerCpuTime = WorkerCpuTime
	end
	if WorkerIdx ~= nil and WorkerIdx >= 1 and WorkerIdx <= Self.ExpectedWorkers then
		Self.WorkerRasterCpuTimes[WorkerIdx] = WorkerCpuTime
	elseif BandStartY ~= nil then
		const Starts: { number }, Ends: { number }, RasterTimes: { number } =
			Self.BandStarts, Self.BandEnds, Self.WorkerRasterCpuTimes
		for Idx = 1, Self.ExpectedWorkers do
			if Starts[Idx] == BandStartY and Ends[Idx] == BandEndY then
				RasterTimes[Idx] = WorkerCpuTime
				break
			end
		end
	end

	Self.UploadCpuTime += UploadCpuTime
	Self.Received += 1
	if Self.Received < Self.ExpectedWorkers then
		return
	end

	WorkerPartitionHelper.UpdateAdaptiveBandWeights(
		Self.WorkerBandWeights,
		Self.WorkerRasterCpuTimes,
		Self.ExpectedWorkers
	)
	Self.QuadRenderer.LastCompositedFrame = Self.CurrentFrame
	if Self.OnFrameComplete then
		Self.OnFrameComplete(Self)
	end
	RendererSyncHelper.SyncImageLabelRect(Self)

	Self.Received = 0
	Self.FrameInFlight = false
	RenderPerfProbe.RecordFrameComplete(Self)
	if Self.OnControllerFeedback then
		Self.OnControllerFeedback(Self.LastGatherCpuTime + Self.MaxStageCpuTime + Self.MaxWorkerCpuTime + Self.UploadCpuTime)
	end
end

return RendererFrameHelper
