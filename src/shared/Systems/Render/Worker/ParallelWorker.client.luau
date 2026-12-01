--!strict
--!native
--!optimize 2

--[=[
	@class ParallelWorker
	Parallel Luau `Actor` worker executing entity staging, parallel local scatter,
	direct peer-to-peer band exchange, `32x32` tile rasterization, and `EditableImage` uploads.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SelfActor = script:GetActor() :: Actor?
if not SelfActor or not SelfActor.Parent then
	return
end

const WorkerFolder = SelfActor.Parent
const StageReturnEvent = WorkerFolder:WaitForChild("StageReturnEvent") :: BindableEvent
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
	const PrepState = RendererCallbackHelper.CreatePrepState()
	SelfActor:BindToMessageParallel("Sync Scene", function(Pos, Size, Dir, Vis, Prop, Ver, Count, Rev, Epoch)
		debug.profilebegin("Prep_SyncScene")
		RendererCallbackHelper.ApplyPrepScene(PrepState, Pos, Size, Dir, Vis, Prop, Ver, Count, Rev, Epoch)
		debug.profileend()
	end)
	SelfActor:BindToMessageParallel("Prep Frame", function(FrameId, CamBuf, SpriteSlice, SpriteCount, ResetDirty)
		RendererCallbackHelper.RunPrepFrame(
			PrepState, WorkerActors, StageReturnEvent, FrameId, CamBuf, SpriteSlice, SpriteCount, ResetDirty
		)
	end)
	SelfActor:BindToMessageParallel("Hist Diff", function(FrameId, DiffOut, MinRow, MaxRow, Elapsed, TriCount)
		RendererCallbackHelper.RunPrepHistDiff(
			PrepState, StageReturnEvent, FrameId, DiffOut, MinRow, MaxRow, Elapsed, TriCount
		)
	end)
	SelfActor:BindToMessageParallel("Stage Returned", function(
		ChunkIdx, FrameId, UntexTris, UntexBounds, UntexCount,
		TexTris, TexBounds, TexCount, ChunkRowDiff, StageElapsed, MinRow, MaxRow
	)
		RendererCallbackHelper.RunPrepStageReturn(
			PrepState, WorkerActors, StageReturnEvent,
			ChunkIdx, FrameId, UntexTris, UntexBounds, UntexCount,
			TexTris, TexBounds, TexCount, ChunkRowDiff, StageElapsed, MinRow, MaxRow
		)
	end)
	SelfActor:SetAttribute("WorkerReady", true)
	return
end

const PrepActor = WorkerFolder:FindFirstChild("RenderPrepWorker") :: Actor?

-- Libraries --
const RenderConfig = require(SharedFolder:WaitForChild("Configs"):WaitForChild("RenderConfig"))
const ParallelWorkerHelper = require(RenderRoot:WaitForChild("Worker"):WaitForChild("ParallelWorkerHelper"))
const TileRasterizerMath = require(RenderRoot:WaitForChild("Rasterizer"):WaitForChild("TileRasterizerMath"))
const RenderMath = require(RenderRoot:WaitForChild("Geometry"):WaitForChild("RenderMath"))
const RenderEntityStageHelper =
	require(RenderRoot:WaitForChild("Geometry"):WaitForChild("RenderStage"):WaitForChild("RenderEntityStageHelper"))
const QuadRendererHelper = require(RenderRoot:WaitForChild("QuadRenderer"):WaitForChild("QuadRendererHelper"))

-- Configs --
const MAX_WIDTH = RenderConfig.RenderWidth :: number
const MAX_HEIGHT = RenderConfig.RenderHeight :: number
const ACTOR_COUNT = RenderConfig.ActorCount :: number
const SelfIdx = (tonumber(string.sub(SelfActor.Name, 13)) or 1) :: number
const PeerActors = table.create(ACTOR_COUNT) :: { Actor }
for i = 1, ACTOR_COUNT do
	PeerActors[i] = WorkerFolder:WaitForChild("RenderWorker" .. tostring(i)) :: Actor
end

-- Tables --
const WorkerState = ParallelWorkerHelper.CreateState()
const WorkerCamFrame: any = {}

-- Local Functions --
local function rasterizeAndUpload(
	UntexBuf: buffer, UntexBytes: number, TexBuf: buffer, TexBytes: number,
	FrameId: number, BandStartY: number, BandEndY: number,
	DynamicWidth: number, DynamicHeight: number, WorkerIdx: number?, SpriteBuf: buffer?, SpriteCount: number?
)
	const WorkerStart = os.clock() :: number
	const ActiveWidth, ActiveHeight = math.clamp(DynamicWidth, 1, MAX_WIDTH), math.clamp(DynamicHeight, 1, MAX_HEIGHT)
	if BandStartY > BandEndY then
		const Elapsed = os.clock() - WorkerStart :: number
		task.synchronize()
		BandReturnEvent:Fire(WorkerState.EmptyPayload, FrameId, BandStartY, BandEndY, ActiveWidth, Elapsed, 0, WorkerIdx)
		return
	end

	const ActiveSpriteCount = (SpriteCount or 0) :: number
	const HasBandSprites = (
		ActiveSpriteCount > 0 and SpriteBuf ~= nil and buffer.len(SpriteBuf) >= QuadRendererHelper.SpriteStride
	) :: boolean
	const BandHeight = BandEndY - BandStartY + 1 :: number
	const BandBytes = BandHeight * ActiveWidth * 4 :: number
	const BandSlice: buffer, BandZSlice: buffer? =
		ParallelWorkerHelper.AcquireBandBuffers(WorkerState, BandBytes, HasBandSprites)

	const BandInput = ParallelWorkerHelper.PrepareBandInput(
		WorkerState, UntexBuf, UntexBytes, TexBuf, TexBytes,
		ActiveWidth, ActiveHeight, BandSlice, BandZSlice, BandStartY, BandEndY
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
		debug.profileend()
	end

	const WorkerCompute = os.clock() - WorkerStart :: number
	const ActiveImg = WorkerState.TargetEditableImage
	task.synchronize()
	if ActiveImg ~= nil then
		debug.profilebegin("Worker_UploadBand")
		const UploadStart = os.clock() :: number
		ActiveImg:WritePixelsBuffer(Vector2.new(0, BandStartY), Vector2.new(ActiveWidth, BandHeight), BandSlice)
		const UploadElapsed = os.clock() - UploadStart :: number
		debug.profileend()
		BandReturnEvent:Fire(
			WorkerState.EmptyPayload, FrameId, BandStartY, BandEndY, ActiveWidth, WorkerCompute, UploadElapsed, WorkerIdx
		)
		return
	end
	BandReturnEvent:Fire(BandSlice, FrameId, BandStartY, BandEndY, ActiveWidth, WorkerCompute, 0, WorkerIdx)
end

local function tryTriggerMeshRaster(FrameId: number)
	if
		WorkerState.MeshFrameId ~= FrameId
		or not WorkerState.MeshSelfReady
		or WorkerState.MeshReceivedCount < WorkerState.MeshExpectedChunks
		or WorkerState.MeshRasterizedFrame == FrameId
	then
		return
	end
	WorkerState.MeshRasterizedFrame = FrameId
	debug.profilebegin("Worker_MergeMesh")
	const OutU, TotalU, OutT, TotalT = ParallelWorkerHelper.MergeMeshBandSlices(WorkerState)
	debug.profileend()
	rasterizeAndUpload(
		OutU, TotalU, OutT, TotalT, FrameId, WorkerState.MeshBandStartY, WorkerState.MeshBandEndY,
		WorkerState.MeshWidth, WorkerState.MeshHeight, SelfIdx, WorkerState.MeshSpriteBuf, WorkerState.MeshSpriteCount
	)
end

-- ============================================================================
-- 1. WORKER RESOURCE BINDINGS
-- ============================================================================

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
-- 2. PARALLEL GEOMETRY STAGING, LOCAL SCATTER & DIRECT MESH RASTERIZATION
-- ============================================================================

SelfActor:BindToMessageParallel("Stage Entities", function(
	ChunkIdx: number, PosSlice: buffer, SizeSlice: buffer, DirSlice: buffer, VisSlice: buffer, PropSlice: buffer,
	ChunkEntityCount: number, CamOrBuf: any, FrameId: number, BandMetaBuf: buffer?, DispatchedChunks: number?,
	ShadowBuf: buffer?, ShadowBytes: number?, SpriteBuf: buffer?, SpriteCount: number?
)
	debug.profilebegin("Worker_StageEntities")
	const StageStart = os.clock() :: number
	local Cam: RenderEntityStageHelper.CameraFrame
	if typeof(CamOrBuf) == "buffer" then
		RenderMath.UnpackCameraFrame(CamOrBuf, WorkerCamFrame, nil, nil)
		Cam = WorkerCamFrame
	else
		Cam = CamOrBuf
	end
	const DiffBytes = ParallelWorkerHelper.PrepareStageInput(
		WorkerState, PosSlice, SizeSlice, DirSlice, VisSlice, PropSlice, ChunkEntityCount, Cam.Height
	)
	const UntexCount: number, TexCount: number = RenderEntityStageHelper.StageEntitySlice(
		WorkerState.SliceCtx, Cam, WorkerState.ScratchCtx, WorkerState.StageOutCtx
	)
	debug.profileend()

	if BandMetaBuf ~= nil then
		debug.profilebegin("Worker_LocalScatter")
		const WorkerCount, ActiveHeight, SelfStartY, SelfEndY =
			ParallelWorkerHelper.ScatterLocalStage(WorkerState, UntexCount, TexCount, BandMetaBuf, SelfIdx)
		const DiffOut, MinRow, MaxRow = ParallelWorkerHelper.PackDiffOnly(WorkerState, DiffBytes)
		const Elapsed = os.clock() - StageStart :: number
		debug.profileend()

		task.synchronize()
		debug.profilebegin("Worker_SendPeerChunks")
		const OutU, OutUB = WorkerState.LocalScatterOutUT, WorkerState.LocalScatterOutUB
		const OutT, OutTB = WorkerState.LocalScatterOutTT, WorkerState.LocalScatterOutTB
		for TargetW = 1, WorkerCount do
			if TargetW ~= SelfIdx then
				PeerActors[TargetW]:SendMessage(
					"Band Chunk", FrameId, SelfIdx, OutU[TargetW], OutUB[TargetW], OutT[TargetW], OutTB[TargetW]
				)
			end
		end
		if PrepActor ~= nil then
			PrepActor:SendMessage("Hist Diff", FrameId, DiffOut, MinRow, MaxRow, Elapsed, UntexCount + TexCount)
		end
		debug.profileend()

		if FrameId < WorkerState.MeshFrameId then return end
		if FrameId > WorkerState.MeshFrameId then
			WorkerState.MeshFrameId, WorkerState.MeshSelfReady, WorkerState.MeshReceivedCount = FrameId, false, 0
		end
		WorkerState.MeshUntexBufs[SelfIdx], WorkerState.MeshUntexBytes[SelfIdx] = OutU[SelfIdx], OutUB[SelfIdx]
		WorkerState.MeshTexBufs[SelfIdx], WorkerState.MeshTexBytes[SelfIdx] = OutT[SelfIdx], OutTB[SelfIdx]
		WorkerState.MeshBandStartY, WorkerState.MeshBandEndY = SelfStartY, SelfEndY
		WorkerState.MeshWidth, WorkerState.MeshHeight = Cam.Width, ActiveHeight
		WorkerState.MeshExpectedChunks = DispatchedChunks or WorkerCount
		WorkerState.MeshShadowBuf, WorkerState.MeshShadowBytes = ShadowBuf or WorkerState.EmptyPayload, ShadowBytes or 0
		WorkerState.MeshSpriteBuf, WorkerState.MeshSpriteCount = SpriteBuf or WorkerState.EmptyPayload, SpriteCount or 0
		WorkerState.MeshSelfReady = true
		WorkerState.MeshReceivedCount += 1
		if WorkerState.MeshReceivedCount >= WorkerState.MeshExpectedChunks and WorkerState.MeshRasterizedFrame ~= FrameId then
			task.desynchronize()
			tryTriggerMeshRaster(FrameId)
		end
		return
	end

	const UntexTrisOut, UntexBoundsOut, TexTrisOut, TexBoundsOut, DiffOut, MinRow, MaxRow =
		ParallelWorkerHelper.PackStageOutput(WorkerState, UntexCount, TexCount, DiffBytes)
	const Elapsed = os.clock() - StageStart :: number
	task.synchronize()
	if PrepActor ~= nil then
		PrepActor:SendMessage(
			"Stage Returned", ChunkIdx, FrameId, UntexTrisOut, UntexBoundsOut, UntexCount,
			TexTrisOut, TexBoundsOut, TexCount, DiffOut, Elapsed, MinRow, MaxRow
		)
	else
		StageReturnEvent:Fire(
			ChunkIdx, FrameId, UntexTrisOut, UntexBoundsOut, UntexCount,
			TexTrisOut, TexBoundsOut, TexCount, DiffOut, Elapsed, MinRow, MaxRow
		)
	end
end)

SelfActor:BindToMessageParallel("Band Chunk", function(
	FrameId: number, SrcIdx: number, UBuf: buffer, UBytes: number, TBuf: buffer, TBytes: number
)
	if FrameId < WorkerState.MeshFrameId then return end
	if FrameId > WorkerState.MeshFrameId then
		WorkerState.MeshFrameId, WorkerState.MeshSelfReady, WorkerState.MeshReceivedCount = FrameId, false, 0
	end
	WorkerState.MeshUntexBufs[SrcIdx], WorkerState.MeshUntexBytes[SrcIdx] = UBuf, UBytes
	WorkerState.MeshTexBufs[SrcIdx], WorkerState.MeshTexBytes[SrcIdx] = TBuf, TBytes
	WorkerState.MeshReceivedCount += 1
	tryTriggerMeshRaster(FrameId)
end)

SelfActor:BindToMessageParallel("Execute Rendering", rasterizeAndUpload)

SelfActor:SetAttribute("WorkerReady", true)
