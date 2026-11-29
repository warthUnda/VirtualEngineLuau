--!strict
--!native
--!optimize 2

--[=[
	@class ParallelWorker
	Parallel Luau `Actor` worker executing entity staging, `32x32` tile rasterization,
	parallel Y-band `QuadRenderer` sprite depth-compositing, and direct `EditableImage` uploads.
]=]

const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

const SelfActor = script:GetActor() :: Actor?
if not SelfActor or not SelfActor.Parent then
	return
end

const WorkerFolder = SelfActor.Parent
const StageReturnEvent = WorkerFolder:WaitForChild("StageReturnEvent") :: BindableEvent
const BandReturnEvent = WorkerFolder:WaitForChild("BandReturnEvent") :: BindableEvent
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const RenderRoot = SharedFolder:WaitForChild("Systems"):WaitForChild("Render")

const RenderConfig = require(SharedFolder:WaitForChild("Configs"):WaitForChild("RenderConfig"))
const VerticeFile = require(RenderRoot:WaitForChild("Core"):WaitForChild("VerticeFile"))
const TileRasterizerMath = require(RenderRoot:WaitForChild("Core"):WaitForChild("TileRasterizerMath"))
const TileTextureCache = require(RenderRoot:WaitForChild("Core"):WaitForChild("TileTextureCache"))
const RenderEntityStageHelper = require(RenderRoot:WaitForChild("Controller"):WaitForChild("RenderEntityStageHelper"))
const TextureTable = require(RenderRoot:WaitForChild("Texture"):WaitForChild("TextureTable"))
const QuadRendererHelper = require(RenderRoot:WaitForChild("QuadRendererHelper"))

const MAX_WIDTH, MAX_HEIGHT = RenderConfig.RenderWidth :: number, RenderConfig.RenderHeight :: number
const TEXTURE_SIZE = RenderConfig.TextureSize :: number
const UNTEXTURED_STRIDE = RenderConfig.UntexturedBufferLayoutSize :: number
const TEXTURED_STRIDE = RenderConfig.RenderBufferLayoutSize :: number
const MAX_STAGED_TRIS = math.max(
	RenderConfig.MinWorkerStagedTriangles,
	(MAX_WIDTH * MAX_HEIGHT * RenderConfig.WorkerBufferMultiplier) // RenderConfig.RenderBufferLayoutSize
) :: number
const CLIP_SCRATCH_BYTES = (RenderConfig.MaxClipPolygonVertices * 24) :: number
const BAND_POOL_SLOTS, STAGE_OUT_BUCKET_BYTES = 4 :: number, 4096 :: number

local TextureWidth, TextureHeight = TEXTURE_SIZE, TEXTURE_SIZE
local CachedDiffBytes, NextBandPoolEvict, NextBandZPoolEvict = 0, 1, 1
local StageBuffersAllocated = false :: boolean
local TargetEditableImage: EditableImage? = nil

const EmptyPayload = buffer.create(0) :: buffer
local CachedDiffOut, StageRowWorkDiff = EmptyPayload, EmptyPayload
local StageUntexTris, StageUntexBounds, StageTexTris, StageTexBounds = EmptyPayload, EmptyPayload, EmptyPayload, EmptyPayload
local CachedStageOutUT, CachedStageOutUB, CachedStageOutTT, CachedStageOutTB = EmptyPayload, EmptyPayload, EmptyPayload, EmptyPayload
local TextureBuffers = TextureTable.GetAllCachedBuffers() :: { [number]: buffer }
const BandPoolBytes, BandPoolBufs = table.create(BAND_POOL_SLOTS, 0), table.create(BAND_POOL_SLOTS, EmptyPayload)
const BandZPoolBytes, BandZPoolBufs = table.create(BAND_POOL_SLOTS, 0), table.create(BAND_POOL_SLOTS, EmptyPayload)

const SliceCtx: RenderEntityStageHelper.EntitySlice = {
	Count = 0, PosBuf = EmptyPayload, SizeBuf = EmptyPayload,
	DirBuf = EmptyPayload, VisBuf = EmptyPayload, PropBuf = EmptyPayload,
}
const ScratchCtx: RenderEntityStageHelper.StageScratch = {
	ScreenVertices = EmptyPayload, ProjectedShapeVerts = EmptyPayload,
	ProjectedVertices = EmptyPayload, ClipBufferA = EmptyPayload, ClipBufferB = EmptyPayload,
}
const StageOutCtx: RenderEntityStageHelper.StageOutput = {
	UntexTris = StageUntexTris, UntexBounds = StageUntexBounds, UntexCount = 0, MaxUntex = MAX_STAGED_TRIS,
	TexTris = StageTexTris, TexBounds = StageTexBounds, TexCount = 0, MaxTex = MAX_STAGED_TRIS,
	RowWorkDiff = StageRowWorkDiff,
}
const BandInputCtx: TileRasterizerMath.BandRenderInput = {
	UntexBuf = EmptyPayload, UntexBytes = 0, TexBuf = EmptyPayload, TexBytes = 0,
	TextureBuffers = TextureBuffers, TextureWidth = TextureWidth, TextureHeight = TextureHeight,
	ActiveWidth = MAX_WIDTH, ActiveHeight = MAX_HEIGHT,
	BandPixelBuf = EmptyPayload, BandZBuf = nil, BandStartY = 0, BandEndY = 0,
}

local function ensureStageBuffers()
	if StageBuffersAllocated then return end
	StageBuffersAllocated = true
	StageUntexTris, StageUntexBounds = buffer.create(MAX_STAGED_TRIS * UNTEXTURED_STRIDE), buffer.create(MAX_STAGED_TRIS * 4)
	StageTexTris, StageTexBounds = buffer.create(MAX_STAGED_TRIS * TEXTURED_STRIDE), buffer.create(MAX_STAGED_TRIS * 4)
	StageRowWorkDiff = buffer.create((MAX_HEIGHT + 1) * 4)
	ScratchCtx.ScreenVertices = buffer.create(VerticeFile.MaxShapeVertices * 12)
	ScratchCtx.ProjectedShapeVerts = buffer.create(VerticeFile.MaxShapeVertices * 12)
	ScratchCtx.ProjectedVertices = buffer.create(CLIP_SCRATCH_BYTES)
	ScratchCtx.ClipBufferA, ScratchCtx.ClipBufferB = buffer.create(CLIP_SCRATCH_BYTES), buffer.create(CLIP_SCRATCH_BYTES)
	StageOutCtx.UntexTris, StageOutCtx.UntexBounds = StageUntexTris, StageUntexBounds
	StageOutCtx.TexTris, StageOutCtx.TexBounds, StageOutCtx.RowWorkDiff = StageTexTris, StageTexBounds, StageRowWorkDiff
end

local function acquireStageOutBuf(PrevBuf: buffer, NeededBytes: number): buffer
	if NeededBytes <= 0 then return EmptyPayload end
	const Bucket = ((NeededBytes + STAGE_OUT_BUCKET_BYTES - 1) // STAGE_OUT_BUCKET_BYTES) * STAGE_OUT_BUCKET_BYTES :: number
	const PrevLen = buffer.len(PrevBuf) :: number
	if PrevLen >= NeededBytes and PrevLen <= Bucket * 2 then return PrevBuf end
	return buffer.create(Bucket)
end

local function acquirePoolBuffer(PoolBytes: { number }, PoolBufs: { buffer }, EvictIdx: number, BandBytes: number): (buffer, number)
	for Slot = 1, BAND_POOL_SLOTS do
		if PoolBytes[Slot] == BandBytes then return PoolBufs[Slot], EvictIdx end
	end
	const NextEvict = if EvictIdx >= BAND_POOL_SLOTS then 1 else EvictIdx + 1
	const NewBuf = buffer.create(BandBytes)
	PoolBytes[EvictIdx], PoolBufs[EvictIdx] = BandBytes, NewBuf
	return NewBuf, NextEvict
end

SelfActor:BindToMessageParallel("Set Target Image", function(NewImage: EditableImage?)
	TargetEditableImage = NewImage
end)

SelfActor:BindToMessageParallel("Set Texture Table", function(NewTextureBuffers: { [number]: buffer }, NewW: number, NewH: number)
	TextureBuffers, TextureWidth, TextureHeight = NewTextureBuffers, NewW, NewH
end)

SelfActor:BindToMessageParallel("Stage Entities", function(
	ChunkIdx: number, PosSlice: buffer, SizeSlice: buffer, DirSlice: buffer, VisSlice: buffer, PropSlice: buffer,
	ChunkEntityCount: number, Cam: RenderEntityStageHelper.CameraFrame, FrameId: number
)
	const StageStart = os.clock() :: number
	ensureStageBuffers()
	const DiffBytes = (Cam.Height + 1) * 4 :: number
	buffer.fill(StageRowWorkDiff, 0, 0, DiffBytes)

	SliceCtx.Count = ChunkEntityCount
	SliceCtx.PosBuf, SliceCtx.SizeBuf, SliceCtx.DirBuf = PosSlice, SizeSlice, DirSlice
	SliceCtx.VisBuf, SliceCtx.PropBuf = VisSlice, PropSlice
	const UntexCount, TexCount = RenderEntityStageHelper.StageEntitySlice(SliceCtx, Cam, ScratchCtx, StageOutCtx)

	local UntexTrisOut, UntexBoundsOut = EmptyPayload, EmptyPayload
	if UntexCount > 0 then
		const UBytes, UBBytes = UntexCount * UNTEXTURED_STRIDE, UntexCount * 4
		CachedStageOutUT, CachedStageOutUB = acquireStageOutBuf(CachedStageOutUT, UBytes), acquireStageOutBuf(CachedStageOutUB, UBBytes)
		UntexTrisOut, UntexBoundsOut = CachedStageOutUT, CachedStageOutUB
		buffer.copy(UntexTrisOut, 0, StageUntexTris, 0, UBytes)
		buffer.copy(UntexBoundsOut, 0, StageUntexBounds, 0, UBBytes)
	end

	local TexTrisOut, TexBoundsOut = EmptyPayload, EmptyPayload
	if TexCount > 0 then
		const TBytes, TBBytes = TexCount * TEXTURED_STRIDE, TexCount * 4
		CachedStageOutTT, CachedStageOutTB = acquireStageOutBuf(CachedStageOutTT, TBytes), acquireStageOutBuf(CachedStageOutTB, TBBytes)
		TexTrisOut, TexBoundsOut = CachedStageOutTT, CachedStageOutTB
		buffer.copy(TexTrisOut, 0, StageTexTris, 0, TBytes)
		buffer.copy(TexBoundsOut, 0, StageTexBounds, 0, TBBytes)
	end

	if DiffBytes ~= CachedDiffBytes then
		CachedDiffOut, CachedDiffBytes = buffer.create(DiffBytes), DiffBytes
	end
	buffer.copy(CachedDiffOut, 0, StageRowWorkDiff, 0, DiffBytes)

	const Elapsed = os.clock() - StageStart :: number
	task.synchronize()
	StageReturnEvent:Fire(ChunkIdx, FrameId, UntexTrisOut, UntexBoundsOut, UntexCount, TexTrisOut, TexBoundsOut, TexCount, CachedDiffOut, Elapsed)
end)

SelfActor:BindToMessageParallel("Execute Rendering", function(
	UntexBuf: buffer, UntexBytes: number, TexBuf: buffer, TexBytes: number,
	FrameId: number, BandStartY: number, BandEndY: number,
	DynamicWidth: number, DynamicHeight: number, WorkerIdx: number?, SpriteBuf: buffer?, SpriteCount: number?
)
	const WorkerStart = os.clock() :: number
	const ActiveWidth, ActiveHeight = math.clamp(DynamicWidth, 1, MAX_WIDTH), math.clamp(DynamicHeight, 1, MAX_HEIGHT)
	if BandStartY > BandEndY then
		const Elapsed = os.clock() - WorkerStart :: number
		task.synchronize()
		BandReturnEvent:Fire(EmptyPayload, FrameId, BandStartY, BandEndY, ActiveWidth, Elapsed, 0, WorkerIdx)
		return
	end

	const BandHeight = BandEndY - BandStartY + 1 :: number
	const BandBytes = BandHeight * ActiveWidth * 4 :: number
	local BandSlice: buffer
	BandSlice, NextBandPoolEvict = acquirePoolBuffer(BandPoolBytes, BandPoolBufs, NextBandPoolEvict, BandBytes)

	const ActiveSpriteCount = (SpriteCount or 0) :: number
	const HasBandSprites = (
		ActiveSpriteCount > 0 and SpriteBuf ~= nil
		and QuadRendererHelper.HasBandOverlap(SpriteBuf, ActiveSpriteCount, BandStartY, BandEndY)
	) :: boolean
	local BandZSlice: buffer? = nil
	if HasBandSprites then
		BandZSlice, NextBandZPoolEvict = acquirePoolBuffer(BandZPoolBytes, BandZPoolBufs, NextBandZPoolEvict, BandBytes)
	end

	BandInputCtx.UntexBuf, BandInputCtx.UntexBytes = UntexBuf, UntexBytes
	BandInputCtx.TexBuf, BandInputCtx.TexBytes = TexBuf, TexBytes
	BandInputCtx.TextureBuffers, BandInputCtx.TextureWidth, BandInputCtx.TextureHeight = TextureBuffers, TextureWidth, TextureHeight
	BandInputCtx.ActiveWidth, BandInputCtx.ActiveHeight = ActiveWidth, ActiveHeight
	BandInputCtx.BandPixelBuf, BandInputCtx.BandZBuf = BandSlice, BandZSlice
	BandInputCtx.BandStartY, BandInputCtx.BandEndY = BandStartY, BandEndY
	const TileStart = os.clock() :: number
	TileRasterizerMath.RasterizeBandDual(BandInputCtx)
	const TileSecs = os.clock() - TileStart :: number
	local SpriteSecs = 0 :: number

	if HasBandSprites and BandZSlice ~= nil and SpriteBuf ~= nil then
		const SprStart = os.clock() :: number
		QuadRendererHelper.RasterizeSpriteBand(
			BandSlice, BandZSlice, ActiveWidth, BandStartY, BandEndY,
			SpriteBuf, ActiveSpriteCount, TextureBuffers, TextureWidth
		)
		SpriteSecs = os.clock() - SprStart
	end

	const CacheHits, CacheMisses = TileTextureCache.ConsumeStats()
	const WorkerCompute = os.clock() - WorkerStart :: number
	const ActiveImg = TargetEditableImage
	task.synchronize()
	if ActiveImg ~= nil then
		const UploadStart = os.clock() :: number
		ActiveImg:WritePixelsBuffer(Vector2.new(0, BandStartY), Vector2.new(ActiveWidth, BandHeight), BandSlice)
		BandReturnEvent:Fire(EmptyPayload, FrameId, BandStartY, BandEndY, ActiveWidth, WorkerCompute, os.clock() - UploadStart, WorkerIdx, TileSecs, SpriteSecs, CacheHits, CacheMisses)
		return
	end
	BandReturnEvent:Fire(BandSlice, FrameId, BandStartY, BandEndY, ActiveWidth, WorkerCompute, 0, WorkerIdx, TileSecs, SpriteSecs, CacheHits, CacheMisses)
end)

SelfActor:SetAttribute("WorkerReady", true)
