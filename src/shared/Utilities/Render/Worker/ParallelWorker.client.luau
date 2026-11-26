--!strict
--!native
--!optimize 2

--[=[
	@class ParallelWorker
	Isolated Actor VM worker executing Pass-1 entity geometry staging and Pass-2 2D tile
	rasterization with steady-state output buffer reuse.
]=]

-- Services --
const Players = game:GetService("Players")
const ReplicatedStorage = game:GetService("ReplicatedStorage")

-- Static References --
const ControllerActor = Players.LocalPlayer:WaitForChild("PlayerScripts"):WaitForChild("Controller") :: Actor
const SelfActor = script.Parent :: Actor
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const RenderRoot = SharedFolder:WaitForChild("Utilities"):WaitForChild("Render")

-- Libraries --
const SystemsConfigs = require(SharedFolder:WaitForChild("SystemsConfigs"))
const VerticeFile = require(RenderRoot:WaitForChild("Core"):WaitForChild("VerticeFile"))
const TileRasterizerMath = require(RenderRoot:WaitForChild("Core"):WaitForChild("TileRasterizerMath"))
const RenderEntityStageHelper = require(RenderRoot:WaitForChild("Controller"):WaitForChild("RenderEntityStageHelper"))
const TextureTable = require(RenderRoot:WaitForChild("Texture"):WaitForChild("TextureTable"))

-- Configs --
const MAX_WIDTH = SystemsConfigs.RenderWidth :: number
const MAX_HEIGHT = SystemsConfigs.RenderHeight :: number
const TEXTURE_SIZE = SystemsConfigs.TextureSize :: number
const UNTEXTURED_STRIDE = SystemsConfigs.UntexturedBufferLayoutSize :: number
const TEXTURED_STRIDE = SystemsConfigs.RenderBufferLayoutSize :: number
const MAX_STAGED_TRIS = SystemsConfigs.WorkerStagedTriangleCapacity :: number
const CLIP_SCRATCH_BYTES = SystemsConfigs.ClipScratchBufferBytes :: number
const BAND_POOL_SLOTS = 4 :: number
const STAGE_OUT_BUCKET_BYTES = 4096 :: number

-- Variables --
local TextureWidth = TEXTURE_SIZE :: number
local TextureHeight = TEXTURE_SIZE :: number
local CachedDiffBytes = 0 :: number
local StageBuffersAllocated = false :: boolean
local NextBandPoolEvict = 1 :: number
local TargetEditableImage: EditableImage? = nil

-- Buffers
const EmptyPayload = buffer.create(0) :: buffer
local CachedDiffOut = EmptyPayload :: buffer
local StageUntexTris = EmptyPayload :: buffer
local StageUntexBounds = EmptyPayload :: buffer
local StageTexTris = EmptyPayload :: buffer
local StageTexBounds = EmptyPayload :: buffer
local StageRowWorkDiff = EmptyPayload :: buffer
local CachedStageOutUT = EmptyPayload :: buffer
local CachedStageOutUB = EmptyPayload :: buffer
local CachedStageOutTT = EmptyPayload :: buffer
local CachedStageOutTB = EmptyPayload :: buffer

-- Tables --
local TextureBuffers = TextureTable.GetAllCachedBuffers() :: { [number]: buffer }
const BandPoolBytes = table.create(BAND_POOL_SLOTS, 0) :: { number }
const BandPoolBufs = table.create(BAND_POOL_SLOTS, EmptyPayload) :: { buffer }

const SliceCtx: RenderEntityStageHelper.EntitySlice = {
	Count = 0,
	PosBuf = EmptyPayload,
	SizeBuf = EmptyPayload,
	DirBuf = EmptyPayload,
	VisBuf = EmptyPayload,
	PropBuf = EmptyPayload,
}

const ScratchCtx: RenderEntityStageHelper.StageScratch = {
	ScreenVertices = EmptyPayload,
	ProjectedShapeVerts = EmptyPayload,
	ProjectedVertices = EmptyPayload,
	ClipBufferA = EmptyPayload,
	ClipBufferB = EmptyPayload,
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

-- Local Functions --

local function ensureStageBuffers()
	if StageBuffersAllocated then
		return
	end
	StageBuffersAllocated = true
	StageUntexTris = buffer.create(MAX_STAGED_TRIS * UNTEXTURED_STRIDE)
	StageUntexBounds = buffer.create(MAX_STAGED_TRIS * 4)
	StageTexTris = buffer.create(MAX_STAGED_TRIS * TEXTURED_STRIDE)
	StageTexBounds = buffer.create(MAX_STAGED_TRIS * 4)
	StageRowWorkDiff = buffer.create((MAX_HEIGHT + 1) * 4)
	ScratchCtx.ScreenVertices = buffer.create(VerticeFile.MaxShapeVertices * 12)
	ScratchCtx.ProjectedShapeVerts = buffer.create(VerticeFile.MaxShapeVertices * 12)
	ScratchCtx.ProjectedVertices = buffer.create(CLIP_SCRATCH_BYTES)
	ScratchCtx.ClipBufferA = buffer.create(CLIP_SCRATCH_BYTES)
	ScratchCtx.ClipBufferB = buffer.create(CLIP_SCRATCH_BYTES)
	StageOutCtx.UntexTris = StageUntexTris
	StageOutCtx.UntexBounds = StageUntexBounds
	StageOutCtx.TexTris = StageTexTris
	StageOutCtx.TexBounds = StageTexBounds
	StageOutCtx.RowWorkDiff = StageRowWorkDiff
end

local function acquireStageOutBuf(PrevBuf: buffer, NeededBytes: number): buffer
	if NeededBytes <= 0 then
		return EmptyPayload
	end
	const Bucket = ((NeededBytes + STAGE_OUT_BUCKET_BYTES - 1) // STAGE_OUT_BUCKET_BYTES) * STAGE_OUT_BUCKET_BYTES :: number
	const PrevLen = buffer.len(PrevBuf) :: number
	if PrevLen >= NeededBytes and PrevLen <= Bucket * 2 then
		return PrevBuf
	end
	return buffer.create(Bucket)
end

local function acquireExactBandBuffer(BandBytes: number): buffer
	for Slot = 1, BAND_POOL_SLOTS do
		if BandPoolBytes[Slot] == BandBytes then
			return BandPoolBufs[Slot]
		end
	end
	const EvictIdx = NextBandPoolEvict :: number
	NextBandPoolEvict = if EvictIdx >= BAND_POOL_SLOTS then 1 else EvictIdx + 1
	const NewBuf = buffer.create(BandBytes)
	BandPoolBytes[EvictIdx] = BandBytes
	BandPoolBufs[EvictIdx] = NewBuf
	return NewBuf
end

-- Functions --
task.desynchronize()

-- ============================================================================
-- 1. PARALLEL GEOMETRY STAGING & 2D TILE BAND RASTERIZATION HANDLERS
-- ============================================================================

SelfActor:BindToMessageParallel(
	"Set Target Image",
	function(NewImage: EditableImage?)
		TargetEditableImage = NewImage
	end
)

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
		ensureStageBuffers()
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
			CachedStageOutUT = acquireStageOutBuf(CachedStageOutUT, UBytes)
			CachedStageOutUB = acquireStageOutBuf(CachedStageOutUB, UBBytes)
			UntexTrisOut = CachedStageOutUT
			UntexBoundsOut = CachedStageOutUB
			buffer.copy(UntexTrisOut, 0, StageUntexTris, 0, UBytes)
			buffer.copy(UntexBoundsOut, 0, StageUntexBounds, 0, UBBytes)
		end

		local TexTrisOut = EmptyPayload :: buffer
		local TexBoundsOut = EmptyPayload :: buffer
		if TexCount > 0 then
			const TBytes = TexCount * TEXTURED_STRIDE :: number
			const TBBytes = TexCount * 4 :: number
			CachedStageOutTT = acquireStageOutBuf(CachedStageOutTT, TBytes)
			CachedStageOutTB = acquireStageOutBuf(CachedStageOutTB, TBBytes)
			TexTrisOut = CachedStageOutTT
			TexBoundsOut = CachedStageOutTB
			buffer.copy(TexTrisOut, 0, StageTexTris, 0, TBytes)
			buffer.copy(TexBoundsOut, 0, StageTexBounds, 0, TBBytes)
		end

		if DiffBytes ~= CachedDiffBytes then
			CachedDiffOut = buffer.create(DiffBytes)
			CachedDiffBytes = DiffBytes
		end
		buffer.copy(CachedDiffOut, 0, StageRowWorkDiff, 0, DiffBytes)

		ControllerActor:SendMessage(
			"Return Staged Geometry",
			ChunkIdx, FrameId,
			UntexTrisOut, UntexBoundsOut, UntexCount,
			TexTrisOut, TexBoundsOut, TexCount,
			CachedDiffOut, os.clock() - StageStart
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
		DynamicHeight: number,
		WorkerIdx: number?
	)
		const WorkerStart = os.clock() :: number
		const ActiveWidth = math.clamp(DynamicWidth, 1, MAX_WIDTH) :: number
		const ActiveHeight = math.clamp(DynamicHeight, 1, MAX_HEIGHT) :: number

		if BandStartY > BandEndY then
			ControllerActor:SendMessage(
				"Return Render Calculations",
				EmptyPayload, FrameId, BandStartY, BandEndY, ActiveWidth, os.clock() - WorkerStart, 0, WorkerIdx
			)
			return
		end

		const BandHeight = BandEndY - BandStartY + 1 :: number
		const BandBytes = BandHeight * ActiveWidth * 4 :: number
		const BandSlice = acquireExactBandBuffer(BandBytes)

		BandInputCtx.UntexBuf = UntexBuf
		BandInputCtx.UntexBytes = UntexBytes
		BandInputCtx.TexBuf = TexBuf
		BandInputCtx.TexBytes = TexBytes
		BandInputCtx.TextureBuffers = TextureBuffers
		BandInputCtx.TextureWidth = TextureWidth
		BandInputCtx.TextureHeight = TextureHeight
		BandInputCtx.ActiveWidth = ActiveWidth
		BandInputCtx.ActiveHeight = ActiveHeight
		BandInputCtx.BandPixelBuf = BandSlice
		BandInputCtx.BandStartY = BandStartY
		BandInputCtx.BandEndY = BandEndY
		TileRasterizerMath.RasterizeBandDual(BandInputCtx)
		const WorkerCompute = os.clock() - WorkerStart :: number

		const ActiveImg = TargetEditableImage
		if ActiveImg ~= nil then
			task.synchronize()
			const UploadStart = os.clock() :: number
			ActiveImg:WritePixelsBuffer(Vector2.new(0, BandStartY), Vector2.new(ActiveWidth, BandHeight), BandSlice)
			const UploadElapsed = os.clock() - UploadStart :: number
			ControllerActor:SendMessage(
				"Return Render Calculations",
				EmptyPayload, FrameId, BandStartY, BandEndY, ActiveWidth, WorkerCompute, UploadElapsed, WorkerIdx
			)
			return
		end

		ControllerActor:SendMessage(
			"Return Render Calculations",
			BandSlice, FrameId, BandStartY, BandEndY, ActiveWidth, WorkerCompute, 0, WorkerIdx
		)
	end
)
