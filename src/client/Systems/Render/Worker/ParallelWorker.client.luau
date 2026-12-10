--!strict
--!optimize 2

--[=[
	@class ParallelWorker
	Parallel Luau `Actor` worker that stages its pre-organized band items and immediately
	jumps into `32x32` tile rasterization without any post-stage serial sync or cross-actor
	triangle exchange, synchronizing only once at the end to upload its band pixels.
]=]

-- Services --
const Players = game:GetService("Players") :: Players
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SelfActor = script:GetActor() :: Actor?
if not SelfActor or not SelfActor.Parent then
	return
end

const WorkerFolder = SelfActor.Parent
const BandReturnEvent = WorkerFolder:WaitForChild("BandReturnEvent") :: BindableEvent
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const ClientFolder = (Players.LocalPlayer :: Player):WaitForChild("PlayerScripts"):WaitForChild("Client")
const RenderRoot = ClientFolder:WaitForChild("Systems"):WaitForChild("Render")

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
			ShadowTris, ShadowBounds, ShadowCount, Width, Height, Epoch,
			SubtreeMask, PrepTicks, BandWorkTicks
		)
			RendererCallbackHelper.RunPrepWorkerChunk(
				PrepState, FrameId, WorkerIdx, BandStartY, BandEndY, BandInfoSlice,
				Ids, Depths, CullCount, SubPos, SubSize, SubParents, SubCount,
				ShadowTris, ShadowBounds, ShadowCount, Width, Height, Epoch,
				SubtreeMask, PrepTicks, BandWorkTicks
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
const WorkerPrepState = WorkerPrepHelper.CreateWorkerPrepState(WorkerState.ScratchCtx)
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
	PrepClockTime: number?,
	SubtreeMask: number?
)
	const WorkerStart = os.clock() :: number
	const ActiveWidth = math.clamp(DynamicWidth, 1, MAX_WIDTH) :: number
	const ActiveHeight = math.clamp(DynamicHeight, 1, MAX_HEIGHT) :: number
	const StageTime = StageElapsed or 0 :: number
	const StagedTris = TriCount or 0 :: number
	const GatherTime = GatherElapsed or 0 :: number
	const ResolvedWorkerIdx = (WorkerIdx or SelfWorkerIdx) :: number

	const FieldPhase = bit32.band(FrameId - 1, 1) :: number
	const TargetRem = (if FieldPhase == 1 then 3 else 1) :: number
	local BandSlice = WorkerState.EmptyPayload :: buffer
	local BandInfoSlice = WorkerState.EmptyPayload :: buffer
	local BandHeight = 0 :: number
	local FieldBandHeight = 0 :: number
	if BandStartY <= BandEndY then
		const ActiveSpriteCount = (SpriteCount or 0) :: number
		const HasBandSprites = (
			ActiveSpriteCount > 0 and SpriteBuf ~= nil and buffer.len(SpriteBuf) >= QuadRendererHelper.SpriteStride
		) :: boolean
		BandHeight = BandEndY - BandStartY + 1
		const StartClamped = (if BandStartY > 0 then BandStartY else 0) :: number
		const FirstFieldY = (StartClamped + bit32.band(TargetRem - StartClamped, 3)) :: number
		const LastFieldY = (BandEndY - bit32.band(BandEndY - TargetRem, 3)) :: number
		if FirstFieldY <= LastFieldY then
			FieldBandHeight = bit32.rshift(LastFieldY - FirstFieldY, 2) + 1
			const BandBytes = (FieldBandHeight * ActiveWidth * 4) :: number
			const AcquiredSlice: buffer, BandZSlice: buffer? =
				ParallelWorkerHelper.AcquireBandBuffers(WorkerState, BandBytes, false)
			BandSlice = AcquiredSlice
			BandInfoSlice = ParallelWorkerHelper.AcquireBandInfoBuffer(WorkerState, BandHeight)

			const BandInput = ParallelWorkerHelper.PrepareBandInput(
				WorkerState, UntexBuf, UntexBytes, TexBuf, TexBytes,
				ActiveWidth, ActiveHeight, BandSlice, BandZSlice, BandStartY, BandEndY, BandInfoSlice,
				if HasBandSprites then SpriteBuf else nil, if HasBandSprites then ActiveSpriteCount else 0, FieldPhase
			)
			debug.profilebegin("Worker_RasterizeBandDual")
			TileRasterizerMath.RasterizeBandDual(BandInput)
			debug.profileend()

			if HasBandSprites and SpriteBuf ~= nil then
				if BandZSlice ~= nil then
					QuadRendererHelper.RasterizeSpriteBand(
						BandSlice, BandZSlice, ActiveWidth, BandStartY, BandEndY,
						SpriteBuf, ActiveSpriteCount, WorkerState.TextureBuffers, WorkerState.TextureWidth, FieldPhase
					)
				end
				RasterInfoBuffer.AddSpriteBandWork(BandInfoSlice, BandStartY, BandEndY, SpriteBuf, ActiveSpriteCount)
			end
			if StageTime > 0 then
				RasterInfoBuffer.AddStageBandTiming(BandInfoSlice, BandHeight, StageTime)
			end
		end
	end

	local IdsSlice, DepthsSlice, CullCount = WorkerState.EmptyPayload, WorkerState.EmptyPayload, 0
	local SubPos, SubSize, SubParents, SubCount =
		WorkerState.EmptyPayload, WorkerState.EmptyPayload, WorkerState.EmptyPayload, 0
	local ShadowTris, ShadowBounds, ShadowCount, PrepEpoch =
		WorkerState.EmptyPayload, WorkerState.EmptyPayload, 0, -1
	local ActivePrepMask: number? = nil
	const RasterElapsed = (os.clock() - WorkerStart) :: number
	const BandWorkTicks = math.floor((StageTime + RasterElapsed) * 1e7 + 0.5) :: number
	local PrepTicks = 0 :: number
	if RunNextPrep == true and PrepActor ~= nil then
		IdsSlice, DepthsSlice, CullCount, SubPos, SubSize, SubParents, SubCount, ShadowTris, ShadowBounds, ShadowCount, PrepEpoch, ActivePrepMask, PrepTicks =
			WorkerPrepHelper.RunShardedPrep(
				WorkerPrepState, ResolvedWorkerIdx, ACTOR_COUNT, WorkerCamFrame, PrepClockTime or 12, SubtreeMask
			)
	end

	const WorkerCompute = (os.clock() - WorkerStart) :: number
	task.synchronize()
	if PrepActor ~= nil then
		if RunNextPrep == true then
			PrepActor:SendMessage(
				"Worker Prep", FrameId, ResolvedWorkerIdx, BandStartY, BandEndY, BandInfoSlice,
				IdsSlice, DepthsSlice, CullCount, SubPos, SubSize, SubParents, SubCount,
				ShadowTris, ShadowBounds, ShadowCount, ActiveWidth, ActiveHeight, PrepEpoch,
				ActivePrepMask, PrepTicks, BandWorkTicks
			)
		elseif BandStartY <= BandEndY then
			PrepActor:SendMessage("Raster Info", FrameId, BandStartY, BandEndY, BandInfoSlice)
		end
	end
	BandReturnEvent:Fire(
		if FieldBandHeight > 0 then BandSlice else WorkerState.EmptyPayload,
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

SelfActor:BindToMessageParallel(
	"Sync Bvh",
	function(Nodes, Bounds, Ids, NodeCount, ItemCount, RootNodes, RootCount, Epoch, Rev)
		WorkerPrepHelper.ApplyWorkerBvh(
			WorkerPrepState, Nodes, Bounds, Ids, NodeCount, ItemCount, RootNodes, RootCount, Epoch, Rev
		)
	end
)

SelfActor:BindToMessageParallel("Sync Subtrees", function(RootNodes, RootCount, Epoch)
	WorkerPrepHelper.ApplyWorkerSubtrees(WorkerPrepState, RootNodes, RootCount, Epoch)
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
	GatherElapsed: number?,
	SubtreeMask: number?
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
			WorkerState, PosSlice, SizeSlice, DirSlice, VisSlice, PropSlice, ItemCount, Cam.Height, BandStartY, BandEndY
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
		typeof(CamOrBuf) == "buffer", ClockTime, SubtreeMask
	)
end)

SelfActor:BindToMessageParallel("Execute Rendering", RasterizeAndUpload)

SelfActor:SetAttribute("WorkerReady", true)
