--!strict
--!native
--!optimize 2

--[=[
	@class ParallelWorker
	Parallel Luau `Actor` worker that stages its pre-organized band items and immediately
	jumps into `32x32` tile rasterization without any post-stage serial sync or cross-actor
	triangle exchange, synchronizing only once at the end to upload its band pixels.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SelfActor = script:GetActor() :: Actor?
if not SelfActor or not SelfActor.Parent then
	return
end

const WorkerFolder = SelfActor.Parent
const BandReturnEvent = WorkerFolder:WaitForChild("BandReturnEvent") :: BindableEvent
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const RenderRoot = SharedFolder:WaitForChild("Systems"):WaitForChild("Render")

if SelfActor:GetAttribute("IsPrepWorker") == true then
	const RenderConfig = require(SharedFolder:WaitForChild("Configs"):WaitForChild("RenderConfig"))
	const RendererCallbackHelper =
		require(RenderRoot:WaitForChild("Renderer"):WaitForChild("RendererCallbackHelper"))
	const ActorCount = RenderConfig.ActorCount :: number
	const WorkerActors = table.create(ActorCount) :: { Actor }
	for i = 1, ActorCount do
		WorkerActors[i] = WorkerFolder:WaitForChild("RenderWorker" .. tostring(i)) :: Actor
	end
	const PrepState = RendererCallbackHelper.CreatePrepState(true)
	SelfActor:BindToMessageParallel("Sync Scene", function(Pos, Size, Dir, Vis, Prop, Ver, Count, Rev, Epoch)
		debug.profilebegin("Prep_SyncScene")
		RendererCallbackHelper.ApplyPrepScene(PrepState, Pos, Size, Dir, Vis, Prop, Ver, Count, Rev, Epoch)
		debug.profileend()
	end)
	SelfActor:BindToMessageParallel("Prep Frame", function(FrameId, CamBuf, SpriteSlice, SpriteCount, ResetDirty)
		RendererCallbackHelper.RunPrepFrame(
			PrepState, WorkerActors, FrameId, CamBuf, SpriteSlice, SpriteCount, ResetDirty
		)
	end)
	SelfActor:BindToMessageParallel("Raster Info", function(FrameId, BandStartY, BandEndY, BandInfoSlice)
		RendererCallbackHelper.RunPrepRasterInfo(PrepState, FrameId, BandStartY, BandEndY, BandInfoSlice)
	end)
	SelfActor:BindToMessageParallel(
		"Worker Prep",
		function(
			FrameId, WorkerIdx, BandStartY, BandEndY, BandInfoSlice,
			Ids, Depths, CullCount, SubPos, SubSize, SubParents, SubCount,
			ShadowTris, ShadowBounds, ShadowCount, Width, Height, Epoch
		)
			RendererCallbackHelper.RunPrepWorkerChunk(
				PrepState, FrameId, WorkerIdx, BandStartY, BandEndY, BandInfoSlice,
				Ids, Depths, CullCount, SubPos, SubSize, SubParents, SubCount,
				ShadowTris, ShadowBounds, ShadowCount, Width, Height, Epoch
			)
		end
	)
	SelfActor:SetAttribute("WorkerReady", true)
	return
end

const PrepActor = WorkerFolder:FindFirstChild("RenderPrepWorker") :: Actor?
const SelfWorkerIdx = (SelfActor:GetAttribute("WorkerIndex") or 1) :: number

-- Libraries --
const RenderConfig = require(SharedFolder:WaitForChild("Configs"):WaitForChild("RenderConfig"))
const ParallelWorkerHelper = require(RenderRoot:WaitForChild("Worker"):WaitForChild("ParallelWorkerHelper"))
const WorkerPrepHelper = require(RenderRoot:WaitForChild("Worker"):WaitForChild("WorkerPrepHelper"))
const TileRasterizerMath = require(RenderRoot:WaitForChild("Rasterizer"):WaitForChild("TileRasterizerMath"))
const RasterInfoBuffer = require(RenderRoot:WaitForChild("Rasterizer"):WaitForChild("RasterInfoBuffer"))
const RenderMath = require(RenderRoot:WaitForChild("Geometry"):WaitForChild("RenderMath"))
const RenderEntityStageHelper =
	require(RenderRoot:WaitForChild("Geometry"):WaitForChild("RenderStage"):WaitForChild("RenderEntityStageHelper"))
const QuadRendererHelper = require(RenderRoot:WaitForChild("QuadRenderer"):WaitForChild("QuadRendererHelper"))

-- Configs --
const ACTOR_COUNT = RenderConfig.ActorCount :: number
const MAX_WIDTH = RenderConfig.RenderWidth :: number
const MAX_HEIGHT = RenderConfig.RenderHeight :: number
const TEXTURED_STRIDE = RenderConfig.RenderBufferLayoutSize :: number

-- Tables --
const WorkerState = ParallelWorkerHelper.CreateState()
const WorkerPrepState = WorkerPrepHelper.CreateWorkerPrepState()
const WorkerCamFrame: any = {}

-- Local Functions --
local function RasterizeAndUpload(
	UntexBuf: buffer,
	UntexBytes: number,
	TexBuf: buffer,
	TexBytes: number,
	FrameId: number,
	BandStartY: number,
	BandEndY: number,
	DynamicWidth: number,
	DynamicHeight: number,
	WorkerIdx: number?,
	SpriteBuf: buffer?,
	SpriteCount: number?,
	StageElapsed: number?,
	TriCount: number?,
	GatherElapsed: number?,
	RunNextPrep: boolean?,
	PrepClockTime: number?
)
	const WorkerStart = os.clock() :: number
	const ActiveWidth = math.clamp(DynamicWidth, 1, MAX_WIDTH) :: number
	const ActiveHeight = math.clamp(DynamicHeight, 1, MAX_HEIGHT) :: number
	const StageTime = StageElapsed or 0 :: number
	const StagedTris = TriCount or 0 :: number
	const GatherTime = GatherElapsed or 0 :: number
	const ResolvedWorkerIdx = (WorkerIdx or SelfWorkerIdx) :: number

	local BandSlice = WorkerState.EmptyPayload :: buffer
	local BandInfoSlice = WorkerState.EmptyPayload :: buffer
	local BandHeight = 0 :: number
	if BandStartY <= BandEndY then
		const ActiveSpriteCount = (SpriteCount or 0) :: number
		const HasBandSprites = (
			ActiveSpriteCount > 0 and SpriteBuf ~= nil and buffer.len(SpriteBuf) >= QuadRendererHelper.SpriteStride
		) :: boolean
		BandHeight = BandEndY - BandStartY + 1
		const BandBytes = BandHeight * ActiveWidth * 4 :: number
		const AcquiredSlice: buffer, BandZSlice: buffer? =
			ParallelWorkerHelper.AcquireBandBuffers(WorkerState, BandBytes, HasBandSprites)
		BandSlice = AcquiredSlice
		BandInfoSlice = ParallelWorkerHelper.AcquireBandInfoBuffer(WorkerState, BandHeight)

		const BandInput = ParallelWorkerHelper.PrepareBandInput(
			WorkerState, UntexBuf, UntexBytes, TexBuf, TexBytes,
			ActiveWidth, ActiveHeight, BandSlice, BandZSlice, BandStartY, BandEndY, BandInfoSlice
		)
		debug.profilebegin("Worker_RasterizeBandDual")
		TileRasterizerMath.RasterizeBandDual(BandInput)
		debug.profileend()

		if HasBandSprites and BandZSlice ~= nil and SpriteBuf ~= nil then
			debug.profilebegin("Worker_RasterizeSprites")
			QuadRendererHelper.RasterizeSpriteBand(
				BandSlice, BandZSlice, ActiveWidth, BandStartY, BandEndY,
				SpriteBuf, ActiveSpriteCount, WorkerState.TextureBuffers, WorkerState.TextureWidth
			)
			RasterInfoBuffer.AddSpriteBandWork(BandInfoSlice, BandStartY, BandEndY, SpriteBuf, ActiveSpriteCount)
			debug.profileend()
		end
	end

	local IdsSlice, DepthsSlice, CullCount = WorkerState.EmptyPayload, WorkerState.EmptyPayload, 0
	local SubPos, SubSize, SubParents, SubCount =
		WorkerState.EmptyPayload, WorkerState.EmptyPayload, WorkerState.EmptyPayload, 0
	local ShadowTris, ShadowBounds, ShadowCount, PrepEpoch =
		WorkerState.EmptyPayload, WorkerState.EmptyPayload, 0, -1
	if RunNextPrep == true and PrepActor ~= nil then
		IdsSlice, DepthsSlice, CullCount, SubPos, SubSize, SubParents, SubCount, ShadowTris, ShadowBounds, ShadowCount, PrepEpoch =
			WorkerPrepHelper.RunShardedPrep(
				WorkerPrepState, ResolvedWorkerIdx, ACTOR_COUNT, WorkerCamFrame, PrepClockTime or 12
			)
	end

	const WorkerCompute = os.clock() - WorkerStart :: number
	const ActiveImg = WorkerState.TargetEditableImage
	task.synchronize()
	if PrepActor ~= nil then
		if RunNextPrep == true then
			PrepActor:SendMessage(
				"Worker Prep", FrameId, ResolvedWorkerIdx, BandStartY, BandEndY, BandInfoSlice,
				IdsSlice, DepthsSlice, CullCount, SubPos, SubSize, SubParents, SubCount,
				ShadowTris, ShadowBounds, ShadowCount, ActiveWidth, ActiveHeight, PrepEpoch
			)
		elseif BandStartY <= BandEndY then
			PrepActor:SendMessage("Raster Info", FrameId, BandStartY, BandEndY, BandInfoSlice)
		end
	end
	if ActiveImg ~= nil and BandStartY <= BandEndY then
		debug.profilebegin("Worker_UploadBand")
		const UploadStart = os.clock() :: number
		ActiveImg:WritePixelsBuffer(Vector2.new(0, BandStartY), Vector2.new(ActiveWidth, BandHeight), BandSlice)
		const UploadElapsed = os.clock() - UploadStart :: number
		debug.profileend()
		BandReturnEvent:Fire(
			WorkerState.EmptyPayload, FrameId, BandStartY, BandEndY, ActiveWidth,
			WorkerCompute, UploadElapsed, ResolvedWorkerIdx, BandInfoSlice, StageTime, StagedTris, GatherTime
		)
		return
	end
	BandReturnEvent:Fire(
		if BandStartY <= BandEndY then BandSlice else WorkerState.EmptyPayload,
		FrameId, BandStartY, BandEndY, ActiveWidth,
		WorkerCompute, 0, ResolvedWorkerIdx, BandInfoSlice, StageTime, StagedTris, GatherTime
	)
end

-- Functions --
-- ============================================================================
-- 1. WORKER RESOURCE & SCENE BINDINGS
-- ============================================================================

SelfActor:BindToMessageParallel("Sync Scene", function(Pos, Size, Dir, Vis, Prop, Ver, Count, Rev, Epoch)
	WorkerPrepHelper.ApplyWorkerScene(WorkerPrepState, Pos, Size, Dir, Vis, Prop, Ver, Count, Rev, Epoch)
end)

SelfActor:BindToMessageParallel("Set Target Image", function(NewImage: EditableImage?)
	WorkerState.TargetEditableImage = NewImage
end)

SelfActor:BindToMessageParallel(
	"Set Texture Table",
	function(NewTextureBuffers: { [number]: buffer }, NewW: number, NewH: number)
		WorkerState.TextureBuffers, WorkerState.TextureWidth, WorkerState.TextureHeight =
			NewTextureBuffers, NewW, NewH
	end
)

-- ============================================================================
-- 2. DIRECT PARALLEL STAGE, RASTERIZATION & SHARDED PREP EXECUTION
-- ============================================================================

SelfActor:BindToMessageParallel("Stage And Rasterize", function(
	PosSlice: buffer,
	SizeSlice: buffer,
	DirSlice: buffer,
	VisSlice: buffer,
	PropSlice: buffer,
	ItemCount: number,
	CamOrBuf: any,
	FrameId: number,
	BandStartY: number,
	BandEndY: number,
	DynamicWidth: number,
	DynamicHeight: number,
	WorkerIdx: number,
	ShadowBuf: buffer?,
	ShadowBytes: number?,
	SpriteBuf: buffer?,
	SpriteCount: number?,
	GatherElapsed: number?
)
	local ClockTime = 12 :: number
	local Cam: RenderEntityStageHelper.CameraFrame
	if typeof(CamOrBuf) == "buffer" then
		ClockTime = RenderMath.UnpackCameraFrame(CamOrBuf, WorkerCamFrame, nil, nil)
		Cam = WorkerCamFrame
	else
		Cam = CamOrBuf
	end

	local UntexCount, TexCount, StageElapsed = 0, 0, 0
	if ItemCount > 0 and BandStartY <= BandEndY then
		debug.profilebegin("Worker_StageEntities")
		const StageStart = os.clock() :: number
		ParallelWorkerHelper.PrepareStageInput(
			WorkerState, PosSlice, SizeSlice, DirSlice, VisSlice, PropSlice, ItemCount, Cam.Height
		)
		UntexCount, TexCount = RenderEntityStageHelper.StageEntitySlice(
			WorkerState.SliceCtx, Cam, WorkerState.ScratchCtx, WorkerState.StageOutCtx
		)
		StageElapsed = os.clock() - StageStart
		debug.profileend()
	end

	const UntexBuf: buffer, UntexBytes: number =
		ParallelWorkerHelper.MergeShadowSlice(WorkerState, UntexCount, ShadowBuf, ShadowBytes)
	const TexBytes = TexCount * TEXTURED_STRIDE :: number
	const TexBuf = if TexBytes > 0 then WorkerState.StageTexTris else WorkerState.EmptyPayload
	const TotalTris = UntexCount + TexCount + ((ShadowBytes or 0) // 32) :: number

	RasterizeAndUpload(
		UntexBuf, UntexBytes, TexBuf, TexBytes,
		FrameId, BandStartY, BandEndY, DynamicWidth, DynamicHeight,
		WorkerIdx, SpriteBuf, SpriteCount, StageElapsed, TotalTris, GatherElapsed,
		typeof(CamOrBuf) == "buffer", ClockTime
	)
end)

SelfActor:BindToMessageParallel("Execute Rendering", RasterizeAndUpload)

SelfActor:SetAttribute("WorkerReady", true)
