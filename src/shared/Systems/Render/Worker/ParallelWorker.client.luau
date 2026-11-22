--!strict
--!native
--!optimize 2

--[=[
	@class ParallelWorker
	Isolated Actor VM worker executing Pass-1 entity geometry staging and Pass-2 32x32 tile
	rasterization with steady-state output buffer reuse.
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
const ConfigsFolder = SharedFolder:WaitForChild("Configs")
const RenderRoot = SharedFolder:WaitForChild("Systems"):WaitForChild("Render")

-- Libraries --
const RenderConfig = require(ConfigsFolder:WaitForChild("RenderConfig"))
const VerticeFile = require(RenderRoot:WaitForChild("Core"):WaitForChild("VerticeFile"))
const TileRasterizerMath = require(RenderRoot:WaitForChild("Core"):WaitForChild("TileRasterizerMath"))
const RenderEntityStageHelper = require(RenderRoot:WaitForChild("Controller"):WaitForChild("RenderEntityStageHelper"))
const TextureTable = require(RenderRoot:WaitForChild("Texture"):WaitForChild("TextureTable"))

-- Configs --
const MAX_WIDTH = RenderConfig.RenderWidth :: number
const MAX_HEIGHT = RenderConfig.RenderHeight :: number
const TEXTURE_SIZE = RenderConfig.TextureSize :: number
const UNTEXTURED_STRIDE = RenderConfig.UntexturedBufferLayoutSize :: number
const TEXTURED_STRIDE = RenderConfig.RenderBufferLayoutSize :: number
const MAX_STAGED_TRIS = RenderConfig.WorkerStagedTriangleCapacity :: number
const CLIP_SCRATCH_BYTES = RenderConfig.ClipScratchBufferBytes :: number

-- Variables --
local TextureWidth = TEXTURE_SIZE :: number
local TextureHeight = TEXTURE_SIZE :: number
local CachedDiffBytes = 0 :: number
local CachedBandBytes = 0 :: number
local TargetEditableImage: EditableImage? = nil

-- Buffers
const EmptyPayload = buffer.create(0) :: buffer
local CachedDiffOut = EmptyPayload :: buffer
local CachedBandSlice = EmptyPayload :: buffer
const StageUntexTris = buffer.create(MAX_STAGED_TRIS * UNTEXTURED_STRIDE) :: buffer
const StageUntexBounds = buffer.create(MAX_STAGED_TRIS * 4) :: buffer
const StageTexTris = buffer.create(MAX_STAGED_TRIS * TEXTURED_STRIDE) :: buffer
const StageTexBounds = buffer.create(MAX_STAGED_TRIS * 4) :: buffer
const StageRowWorkDiff = buffer.create((MAX_HEIGHT + 1) * 4) :: buffer

-- Tables --
local TextureBuffers = TextureTable.GetAllCachedBuffers() :: { [number]: buffer }

const SliceCtx: RenderEntityStageHelper.EntitySlice = {
	Count = 0,
	PosBuf = EmptyPayload,
	SizeBuf = EmptyPayload,
	DirBuf = EmptyPayload,
	VisBuf = EmptyPayload,
	PropBuf = EmptyPayload,
}

const ScratchCtx: RenderEntityStageHelper.StageScratch = {
	ScreenVertices = buffer.create(VerticeFile.MaxShapeVertices * 12),
	ProjectedShapeVerts = buffer.create(VerticeFile.MaxShapeVertices * 12),
	ProjectedVertices = buffer.create(CLIP_SCRATCH_BYTES),
	ClipBufferA = buffer.create(CLIP_SCRATCH_BYTES),
	ClipBufferB = buffer.create(CLIP_SCRATCH_BYTES),
}

const StageOutCtx: RenderEntityStageHelper.StageOutput = {
	UntexTris = StageUntexTris,
	UntexBounds = StageUntexBounds,
	UntexCount = 0,
	MaxUntex = MAX_STAGED_TRIS,
	TexTris = StageTexTris,
	TexBounds = StageTexBounds,
	TexCount = 0,
	MaxTex = MAX_STAGED_TRIS,
	RowWorkDiff = StageRowWorkDiff,
}

const BandInputCtx: TileRasterizerMath.BandRenderInput = {
	UntexBuf = EmptyPayload,
	UntexBytes = 0,
	TexBuf = EmptyPayload,
	TexBytes = 0,
	TextureBuffers = TextureBuffers,
	TextureWidth = TextureWidth,
	TextureHeight = TextureHeight,
	ActiveWidth = MAX_WIDTH,
	ActiveHeight = MAX_HEIGHT,
	BandPixelBuf = EmptyPayload,
	BandStartY = 0,
	BandEndY = 0,
}

-- Functions --
-- ============================================================================
-- 1. PARALLEL GEOMETRY STAGING & 2D TILE BAND RASTERIZATION HANDLERS
-- ============================================================================

SelfActor:BindToMessageParallel("Set Target Image", function(NewImage: EditableImage?)
	TargetEditableImage = NewImage
end)

SelfActor:BindToMessageParallel(
	"Set Texture Table",
	function(NewTextureBuffers: { [number]: buffer }, NewWidth: number, NewHeight: number)
		TextureBuffers = NewTextureBuffers
		TextureWidth = NewWidth
		TextureHeight = NewHeight
	end
)

SelfActor:BindToMessageParallel(
	"Stage Entities",
	function(
		ChunkIdx: number,
		PosSlice: buffer,
		SizeSlice: buffer,
		DirSlice: buffer,
		VisSlice: buffer,
		PropSlice: buffer,
		ChunkEntityCount: number,
		Cam: RenderEntityStageHelper.CameraFrame,
		FrameId: number
	)
		const StageStart = os.clock() :: number
		const DiffBytes = (Cam.Height + 1) * 4 :: number
		buffer.fill(StageRowWorkDiff, 0, 0, DiffBytes)

		SliceCtx.Count = ChunkEntityCount
		SliceCtx.PosBuf = PosSlice
		SliceCtx.SizeBuf = SizeSlice
		SliceCtx.DirBuf = DirSlice
		SliceCtx.VisBuf = VisSlice
		SliceCtx.PropBuf = PropSlice

		const UntexCount: number, TexCount: number =
			RenderEntityStageHelper.StageEntitySlice(SliceCtx, Cam, ScratchCtx, StageOutCtx)

		local UntexTrisOut = EmptyPayload :: buffer
		local UntexBoundsOut = EmptyPayload :: buffer
		if UntexCount > 0 then
			const UBytes = UntexCount * UNTEXTURED_STRIDE :: number
			const UBBytes = UntexCount * 4 :: number
			UntexTrisOut = buffer.create(UBytes)
			UntexBoundsOut = buffer.create(UBBytes)
			buffer.copy(UntexTrisOut, 0, StageUntexTris, 0, UBytes)
			buffer.copy(UntexBoundsOut, 0, StageUntexBounds, 0, UBBytes)
		end

		local TexTrisOut = EmptyPayload :: buffer
		local TexBoundsOut = EmptyPayload :: buffer
		if TexCount > 0 then
			const TBytes = TexCount * TEXTURED_STRIDE :: number
			const TBBytes = TexCount * 4 :: number
			TexTrisOut = buffer.create(TBytes)
			TexBoundsOut = buffer.create(TBBytes)
			buffer.copy(TexTrisOut, 0, StageTexTris, 0, TBytes)
			buffer.copy(TexBoundsOut, 0, StageTexBounds, 0, TBBytes)
		end

		if DiffBytes ~= CachedDiffBytes then
			CachedDiffOut = buffer.create(DiffBytes)
			CachedDiffBytes = DiffBytes
		end
		buffer.copy(CachedDiffOut, 0, StageRowWorkDiff, 0, DiffBytes)

		const Elapsed = os.clock() - StageStart :: number
		task.synchronize()
		StageReturnEvent:Fire(
			ChunkIdx,
			FrameId,
			UntexTrisOut,
			UntexBoundsOut,
			UntexCount,
			TexTrisOut,
			TexBoundsOut,
			TexCount,
			CachedDiffOut,
			Elapsed
		)
	end
)

SelfActor:BindToMessageParallel(
	"Execute Rendering",
	function(
		UntexBuf: buffer,
		UntexBytes: number,
		TexBuf: buffer,
		TexBytes: number,
		FrameId: number,
		BandStartY: number,
		BandEndY: number,
		DynamicWidth: number,
		DynamicHeight: number
	)
		const WorkerStart = os.clock() :: number
		const ActiveWidth = math.clamp(DynamicWidth, 1, MAX_WIDTH) :: number
		const ActiveHeight = math.clamp(DynamicHeight, 1, MAX_HEIGHT) :: number

		if BandStartY > BandEndY then
			const Elapsed = os.clock() - WorkerStart :: number
			task.synchronize()
			BandReturnEvent:Fire(EmptyPayload, FrameId, BandStartY, BandEndY, ActiveWidth, Elapsed, 0)
			return
		end

		const BandHeight = BandEndY - BandStartY + 1 :: number
		const BandBytes = BandHeight * ActiveWidth * 4 :: number
		if BandBytes ~= CachedBandBytes then
			CachedBandSlice = buffer.create(BandBytes)
			CachedBandBytes = BandBytes
		end

		BandInputCtx.UntexBuf = UntexBuf
		BandInputCtx.UntexBytes = UntexBytes
		BandInputCtx.TexBuf = TexBuf
		BandInputCtx.TexBytes = TexBytes
		BandInputCtx.TextureBuffers = TextureBuffers
		BandInputCtx.TextureWidth = TextureWidth
		BandInputCtx.TextureHeight = TextureHeight
		BandInputCtx.ActiveWidth = ActiveWidth
		BandInputCtx.ActiveHeight = ActiveHeight
		BandInputCtx.BandPixelBuf = CachedBandSlice
		BandInputCtx.BandStartY = BandStartY
		BandInputCtx.BandEndY = BandEndY
		TileRasterizerMath.RasterizeBandDual(BandInputCtx)
		const WorkerCompute = os.clock() - WorkerStart :: number

		const ActiveImg = TargetEditableImage
		task.synchronize()
		if ActiveImg ~= nil then
			const UploadStart = os.clock() :: number
			ActiveImg:WritePixelsBuffer(Vector2.new(0, BandStartY), Vector2.new(ActiveWidth, BandHeight), CachedBandSlice)
			const UploadElapsed = os.clock() - UploadStart :: number
			BandReturnEvent:Fire(EmptyPayload, FrameId, BandStartY, BandEndY, ActiveWidth, WorkerCompute, UploadElapsed)
			return
		end

		BandReturnEvent:Fire(CachedBandSlice, FrameId, BandStartY, BandEndY, ActiveWidth, WorkerCompute, 0)
	end
)

SelfActor:SetAttribute("WorkerReady", true)
