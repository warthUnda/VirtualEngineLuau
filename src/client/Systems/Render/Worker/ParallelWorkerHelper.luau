--!strict
--!optimize 2

--[=[
	@class ParallelWorkerHelper
	Manages per-Actor worker state, zero-churn staging scratch/output buffers,
	1-slot band pixel/info pools (plus opt-in Z buffer), shadow stream merging,
	and rasterization input descriptors for `ParallelWorker`.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const SharedRenderRoot = SharedFolder:WaitForChild("Systems"):WaitForChild("Render")
const RenderRoot = script.Parent.Parent

-- Libraries --
const RenderConfig = require(SharedFolder:WaitForChild("Configs"):WaitForChild("RenderConfig"))
const VerticeFile =
	require(SharedRenderRoot:WaitForChild("Geometry"):WaitForChild("Vertice"):WaitForChild("VerticeFile"))
const TileRasterizerMath = require(RenderRoot:WaitForChild("Rasterizer"):WaitForChild("TileRasterizerMath"))
const RenderEntityStageHelper =
	require(RenderRoot:WaitForChild("Geometry"):WaitForChild("RenderStage"):WaitForChild("RenderEntityStageHelper"))
const TextureTable = require(SharedRenderRoot:WaitForChild("Texture"):WaitForChild("TextureTable"))

-- Configs --
const MAX_WIDTH, MAX_HEIGHT = RenderConfig.RenderWidth :: number, RenderConfig.RenderHeight :: number
const TEXTURE_SIZE = RenderConfig.TextureSize :: number
const UNTEXTURED_STRIDE = RenderConfig.UntexturedBufferLayoutSize :: number
const TEXTURED_STRIDE = RenderConfig.RenderBufferLayoutSize :: number
const MAX_STAGED_TRIS = math.max(
	RenderConfig.MinWorkerStagedTriangles,
	MAX_WIDTH * MAX_HEIGHT * RenderConfig.WorkerBufferMultiplier // RenderConfig.RenderBufferLayoutSize
) :: number
const INITIAL_UNTEX_TRIS = math.min(RenderConfig.InitialWorkerUntexCapacity or 1536, MAX_STAGED_TRIS) :: number
const INITIAL_TEX_TRIS = math.min(RenderConfig.InitialWorkerTexCapacity or 384, MAX_STAGED_TRIS) :: number
const CLIP_SCRATCH_BYTES = (RenderConfig.MaxClipPolygonVertices * 24) :: number
const BAND_POOL_SLOTS = 1 :: number
const STAGE_OUT_BUCKET_BYTES = 1024 :: number

export type WorkerState = {
	EmptyPayload: buffer, TextureWidth: number, TextureHeight: number,
	TextureBuffers: { [number]: buffer }, TargetEditableImage: EditableImage?,
	StageBuffersAllocated: boolean, CachedDiffBytes: number, PrevDiffOff: number, PrevDiffLen: number,
	NextBandPoolEvict: number, NextBandInfoPoolEvict: number, OptionalBandZBuf: buffer?,
	CachedDiffOut: buffer, StageRowWorkDiff: buffer,
	StageUntexTris: buffer, StageUntexBounds: buffer, StageTexTris: buffer, StageTexBounds: buffer,
	CachedStageOutUT: buffer, CachedStageOutUB: buffer, CachedStageOutTT: buffer, CachedStageOutTB: buffer,
	MergedUntexBuf: buffer,
	BandPoolBytes: { number }, BandPoolBufs: { buffer },
	BandInfoPoolBytes: { number }, BandInfoPoolBufs: { buffer },
	SliceCtx: RenderEntityStageHelper.EntitySlice,
	ScratchCtx: RenderEntityStageHelper.StageScratch,
	StageOutCtx: RenderEntityStageHelper.StageOutput,
	BandInputCtx: TileRasterizerMath.BandRenderInput,
}

-- Tables --
local ParallelWorkerHelper = {}

-- Local Functions --
local function AcquireStageOutBuf(EmptyPayload: buffer, PrevBuf: buffer, NeededBytes: number): buffer
	if NeededBytes <= 0 then return EmptyPayload end
	const Bucket = STAGE_OUT_BUCKET_BYTES
		* ((NeededBytes + STAGE_OUT_BUCKET_BYTES - 1) // STAGE_OUT_BUCKET_BYTES) :: number
	const PrevLen = buffer.len(PrevBuf) :: number
	if PrevLen >= NeededBytes and PrevLen <= Bucket + STAGE_OUT_BUCKET_BYTES then return PrevBuf end
	return buffer.create(Bucket)
end

local function AcquirePoolBuffer(
	PoolBytes: { number }, PoolBufs: { buffer }, EvictIdx: number, NeededBytes: number
): (buffer, number)
	for Slot = 1, BAND_POOL_SLOTS do
		if PoolBytes[Slot] == NeededBytes then return PoolBufs[Slot], EvictIdx end
	end
	const NextEvict = if EvictIdx >= BAND_POOL_SLOTS then 1 else EvictIdx + 1 :: number
	const NewBuf = buffer.create(NeededBytes)
	PoolBytes[EvictIdx], PoolBufs[EvictIdx] = NeededBytes, NewBuf
	return NewBuf, NextEvict
end

-- Functions --
-- ============================================================================
-- 1. STATE INITIALIZATION & BUFFER MANAGEMENT
-- ============================================================================

--[=[
	Creates an isolated per-worker state table with pre-sized pools and reusable context records.
	@return WorkerState -- Initialized worker state.
]=]
function ParallelWorkerHelper.CreateState(): WorkerState
	const EmptyPayload = buffer.create(0) :: buffer
	const TextureBuffers = TextureTable.GetAllCachedBuffers() :: { [number]: buffer }
	return {
		EmptyPayload = EmptyPayload, TextureWidth = TEXTURE_SIZE, TextureHeight = TEXTURE_SIZE,
		TextureBuffers = TextureBuffers, TargetEditableImage = nil, StageBuffersAllocated = false,
		CachedDiffBytes = 0, PrevDiffOff = 0, PrevDiffLen = 0,
		NextBandPoolEvict = 1, NextBandInfoPoolEvict = 1, OptionalBandZBuf = nil,
		CachedDiffOut = EmptyPayload, StageRowWorkDiff = EmptyPayload,
		StageUntexTris = EmptyPayload, StageUntexBounds = EmptyPayload,
		StageTexTris = EmptyPayload, StageTexBounds = EmptyPayload,
		CachedStageOutUT = EmptyPayload, CachedStageOutUB = EmptyPayload,
		CachedStageOutTT = EmptyPayload, CachedStageOutTB = EmptyPayload,
		MergedUntexBuf = EmptyPayload,
		BandPoolBytes = table.create(BAND_POOL_SLOTS, 0), BandPoolBufs = table.create(BAND_POOL_SLOTS, EmptyPayload),
		BandInfoPoolBytes = table.create(BAND_POOL_SLOTS, 0), BandInfoPoolBufs = table.create(BAND_POOL_SLOTS, EmptyPayload),
		SliceCtx = {
			Count = 0, PosBuf = EmptyPayload, SizeBuf = EmptyPayload,
			DirBuf = EmptyPayload, VisBuf = EmptyPayload, PropBuf = EmptyPayload,
			CompactRotDir = false,
		},
		ScratchCtx = {
			ScreenVertices = buffer.create(VerticeFile.MaxShapeVertices * 12),
			ProjectedShapeVerts = buffer.create(VerticeFile.MaxShapeVertices * 12),
			ProjectedVertices = buffer.create(CLIP_SCRATCH_BYTES),
			ClipBufferA = buffer.create(CLIP_SCRATCH_BYTES),
			ClipBufferB = buffer.create(CLIP_SCRATCH_BYTES),
		},
		StageOutCtx = {
			UntexTris = EmptyPayload, UntexBounds = EmptyPayload, UntexCount = 0, MaxUntex = INITIAL_UNTEX_TRIS,
			TexTris = EmptyPayload, TexBounds = EmptyPayload, TexCount = 0, MaxTex = INITIAL_TEX_TRIS,
			RowWorkDiff = EmptyPayload,
		},
		BandInputCtx = {
			UntexBuf = EmptyPayload, UntexBytes = 0, TexBuf = EmptyPayload, TexBytes = 0,
			TextureBuffers = TextureBuffers, TextureWidth = TEXTURE_SIZE, TextureHeight = TEXTURE_SIZE,
			ActiveWidth = MAX_WIDTH, ActiveHeight = MAX_HEIGHT,
			BandPixelBuf = EmptyPayload, BandZBuf = nil, BandStartY = 0, BandEndY = 0, BandInfoBuf = nil,
			SpriteBuf = nil, SpriteCount = 0, FieldPhase = nil,
		},
	}
end

--[=[
	Lazily allocates stage scratch/output buffers on first use, zeroes `StageRowWorkDiff`,
	and populates `State.SliceCtx` for `RenderEntityStageHelper.StageEntitySlice`.
	@param State WorkerState -- Worker state table.
	@param PosSlice buffer -- Packed entity positions slice.
	@param SizeSlice buffer -- Packed entity sizes slice.
	@param DirSlice buffer -- Packed entity directions slice.
	@param VisSlice buffer -- Packed entity visuals slice.
	@param PropSlice buffer -- Packed entity settings slice.
	@param ChunkEntityCount number -- Number of entities in the slice.
	@param CamHeight number -- Active camera frame height in pixels.
	@return number -- Byte length of `StageRowWorkDiff` for this frame height.
]=]
function ParallelWorkerHelper.PrepareStageInput(
	State: WorkerState, PosSlice: buffer, SizeSlice: buffer, DirSlice: buffer,
	VisSlice: buffer, PropSlice: buffer, ChunkEntityCount: number, CamHeight: number,
	BandStartY: number?, BandEndY: number?
): number
	if not State.StageBuffersAllocated then
		State.StageBuffersAllocated = true
		State.StageUntexTris = buffer.create(INITIAL_UNTEX_TRIS * UNTEXTURED_STRIDE)
		State.StageUntexBounds = buffer.create(INITIAL_UNTEX_TRIS * 4)
		State.StageTexTris = buffer.create(INITIAL_TEX_TRIS * TEXTURED_STRIDE)
		State.StageTexBounds = buffer.create(INITIAL_TEX_TRIS * 4)
		State.StageRowWorkDiff = buffer.create((MAX_HEIGHT + 1) * 4)

		const StageOutCtx = State.StageOutCtx
		StageOutCtx.UntexTris, StageOutCtx.UntexBounds = State.StageUntexTris, State.StageUntexBounds
		StageOutCtx.TexTris, StageOutCtx.TexBounds = State.StageTexTris, State.StageTexBounds
		StageOutCtx.RowWorkDiff = State.StageRowWorkDiff
	end

	const DiffBytes = (CamHeight + 1) * 4 :: number
	const StageOut = State.StageOutCtx
	if BandStartY ~= nil and BandEndY ~= nil then
		StageOut.BandMinY, StageOut.BandMaxY, StageOut.SkipRowWork = BandStartY, BandEndY, true
	else
		StageOut.BandMinY, StageOut.BandMaxY, StageOut.SkipRowWork = nil, nil, false
		buffer.fill(State.StageRowWorkDiff, 0, 0, DiffBytes)
	end
	const SliceCtx = State.SliceCtx
	SliceCtx.Count = ChunkEntityCount
	SliceCtx.CompactRotDir = true
	SliceCtx.PosBuf, SliceCtx.SizeBuf, SliceCtx.DirBuf = PosSlice, SizeSlice, DirSlice
	SliceCtx.VisBuf, SliceCtx.PropBuf = VisSlice, PropSlice
	return DiffBytes
end

--[=[
	Copies staged triangle and bounded scanline-diff slices into bucketed pooled output buffers.
	@param State WorkerState -- Worker state table.
	@param UntexCount number -- Staged untextured triangle count.
	@param TexCount number -- Staged textured triangle count.
	@param DiffBytes number -- Active byte length of `StageRowWorkDiff`.
	@return (buffer, buffer, buffer, buffer, buffer, number, number) -- Packed buffers and active diff row bounds.
]=]
function ParallelWorkerHelper.PackStageOutput(
	State: WorkerState, UntexCount: number, TexCount: number, DiffBytes: number
): (buffer, buffer, buffer, buffer, buffer, number, number)
	const EmptyPayload = State.EmptyPayload
	const StageOutCtx = State.StageOutCtx
	State.StageUntexTris, State.StageUntexBounds = StageOutCtx.UntexTris, StageOutCtx.UntexBounds
	State.StageTexTris, State.StageTexBounds = StageOutCtx.TexTris, StageOutCtx.TexBounds
	local UntexTrisOut, UntexBoundsOut = EmptyPayload, EmptyPayload
	if UntexCount > 0 then
		const UBytes, UBBytes = UntexCount * UNTEXTURED_STRIDE, UntexCount * 4
		State.CachedStageOutUT = AcquireStageOutBuf(EmptyPayload, State.CachedStageOutUT, UBytes)
		State.CachedStageOutUB = AcquireStageOutBuf(EmptyPayload, State.CachedStageOutUB, UBBytes)
		UntexTrisOut, UntexBoundsOut = State.CachedStageOutUT, State.CachedStageOutUB
		buffer.copy(UntexTrisOut, 0, State.StageUntexTris, 0, UBytes)
		buffer.copy(UntexBoundsOut, 0, State.StageUntexBounds, 0, UBBytes)
	end

	local TexTrisOut, TexBoundsOut = EmptyPayload, EmptyPayload
	if TexCount > 0 then
		const TBytes, TBBytes = TexCount * TEXTURED_STRIDE, TexCount * 4
		State.CachedStageOutTT = AcquireStageOutBuf(EmptyPayload, State.CachedStageOutTT, TBytes)
		State.CachedStageOutTB = AcquireStageOutBuf(EmptyPayload, State.CachedStageOutTB, TBBytes)
		TexTrisOut, TexBoundsOut = State.CachedStageOutTT, State.CachedStageOutTB
		buffer.copy(TexTrisOut, 0, State.StageTexTris, 0, TBytes)
		buffer.copy(TexBoundsOut, 0, State.StageTexBounds, 0, TBBytes)
	end

	if DiffBytes ~= State.CachedDiffBytes then
		State.CachedDiffOut, State.CachedDiffBytes = buffer.create(DiffBytes), DiffBytes
		State.PrevDiffOff, State.PrevDiffLen = 0, 0
	elseif State.PrevDiffLen > 0 then
		buffer.fill(State.CachedDiffOut, State.PrevDiffOff, 0, State.PrevDiffLen)
		State.PrevDiffLen = 0
	end

	const DiffBuf, RowCount = State.StageRowWorkDiff, DiffBytes // 4
	local MinRow, MaxRow = -1, 0
	for Row = 0, RowCount - 1 do
		if buffer.readi32(DiffBuf, Row * 4) ~= 0 then MinRow = Row; break end
	end
	if MinRow >= 0 then
		for Row = RowCount - 1, MinRow, -1 do
			if buffer.readi32(DiffBuf, Row * 4) ~= 0 then MaxRow = Row; break end
		end
		const StartByte, CopyBytes = MinRow * 4, (MaxRow - MinRow + 1) * 4
		buffer.copy(State.CachedDiffOut, StartByte, DiffBuf, StartByte, CopyBytes)
		State.PrevDiffOff, State.PrevDiffLen = StartByte, CopyBytes
	else
		MinRow = 1
	end
	return UntexTrisOut, UntexBoundsOut, TexTrisOut, TexBoundsOut, State.CachedDiffOut, MinRow, MaxRow
end

--[=[
	Appends a pre-scattered shadow triangle slice to locally staged untextured triangles
	in place (zero-copy when within capacity) so rasterization can begin immediately.
	@param State WorkerState -- Worker state table.
	@param UntexCount number -- Locally staged untextured triangle count.
	@param ShadowBuf buffer? -- Pre-scattered shadow untextured triangle slice.
	@param ShadowBytes number? -- Active byte length of `ShadowBuf`.
	@return (buffer, number) -- Combined untextured triangle buffer and total byte length.
]=]
function ParallelWorkerHelper.MergeShadowSlice(
	State: WorkerState, UntexCount: number, ShadowBuf: buffer?, ShadowBytes: number?
): (buffer, number)
	State.StageUntexTris, State.StageUntexBounds = State.StageOutCtx.UntexTris, State.StageOutCtx.UntexBounds
	State.StageTexTris, State.StageTexBounds = State.StageOutCtx.TexTris, State.StageOutCtx.TexBounds
	const BaseBytes, ExtraBytes = UntexCount * UNTEXTURED_STRIDE, ShadowBytes or 0
	if ExtraBytes <= 0 or ShadowBuf == nil then
		return if BaseBytes > 0 then State.StageUntexTris else State.EmptyPayload, BaseBytes
	end
	if BaseBytes <= 0 then return ShadowBuf, ExtraBytes end
	const TotalBytes = BaseBytes + ExtraBytes :: number
	if TotalBytes <= buffer.len(State.StageUntexTris) then
		buffer.copy(State.StageUntexTris, BaseBytes, ShadowBuf, 0, ExtraBytes)
		return State.StageUntexTris, TotalBytes
	end
	State.MergedUntexBuf = AcquireStageOutBuf(State.EmptyPayload, State.MergedUntexBuf, TotalBytes)
	buffer.copy(State.MergedUntexBuf, 0, State.StageUntexTris, 0, BaseBytes)
	buffer.copy(State.MergedUntexBuf, BaseBytes, ShadowBuf, 0, ExtraBytes)
	return State.MergedUntexBuf, TotalBytes
end

--[=[
	Acquires a pooled RGBA pixel slice and optional depth slice for a worker Y-band.
	@param State WorkerState -- Worker state table.
	@param BandBytes number -- Byte length of the band pixel/depth buffer.
	@param NeedsZBuffer boolean? -- Optional flag for whether billboard sprites require a band Z-buffer.
	@return (buffer, buffer?) -- `(BandSlice, BandZSlice)`.
]=]
function ParallelWorkerHelper.AcquireBandBuffers(
	State: WorkerState, BandBytes: number, NeedsZBuffer: boolean?
): (buffer, buffer?)
	const BandSlice: buffer, NextBandEvict: number =
		AcquirePoolBuffer(State.BandPoolBytes, State.BandPoolBufs, State.NextBandPoolEvict, BandBytes)
	State.NextBandPoolEvict = NextBandEvict
	if NeedsZBuffer ~= true then
		return BandSlice, nil
	end
	-- Opt-in only (live workers composite sprites per-strip inside RasterizeBandDual): single lazy Z buffer.
	local ZBuf = State.OptionalBandZBuf
	if ZBuf == nil or buffer.len(ZBuf) ~= BandBytes then
		ZBuf = buffer.create(BandBytes)
		State.OptionalBandZBuf = ZBuf
	end
	return BandSlice, ZBuf
end

--[=[
	Acquires a pooled `BandHeight * 4` byte `u32` raster info buffer for a worker Y-band.
	@param State WorkerState -- Worker state table.
	@param BandHeight number -- Number of scanlines in the worker band.
	@return buffer -- Pooled band info buffer.
]=]
function ParallelWorkerHelper.AcquireBandInfoBuffer(State: WorkerState, BandHeight: number): buffer
	if BandHeight <= 0 then return State.EmptyPayload end
	const InfoSlice: buffer, NextEvict: number =
		AcquirePoolBuffer(State.BandInfoPoolBytes, State.BandInfoPoolBufs, State.NextBandInfoPoolEvict, BandHeight * 4)
	State.NextBandInfoPoolEvict = NextEvict
	return InfoSlice
end

--[=[
	Updates `State.BandInputCtx` in place for `TileRasterizerMath.RasterizeBandDual`.
	@param State WorkerState -- Worker state table.
	@param UntexBuf buffer -- Untextured triangle buffer.
	@param UntexBytes number -- Active untextured triangle byte length.
	@param TexBuf buffer -- Textured triangle buffer.
	@param TexBytes number -- Active textured triangle byte length.
	@param ActiveWidth number -- Clamped active frame width.
	@param ActiveHeight number -- Clamped active frame height.
	@param BandSlice buffer -- Band RGBA pixel buffer.
	@param BandZSlice buffer? -- Optional band Z-buffer.
	@param BandStartY number -- Inclusive band start scanline.
	@param BandEndY number -- Inclusive band end scanline.
	@param BandInfoSlice buffer? -- Optional output band raster info buffer.
	@param SpriteBuf buffer? -- Optional staged billboard sprite record buffer.
	@param SpriteCount number? -- Optional staged billboard sprite count.
	@param FieldPhase number? -- Optional interlace field phase (`0` or `1`; `nil` renders all odd rows).
	@return TileRasterizerMath.BandRenderInput -- Populated descriptor.
]=]
function ParallelWorkerHelper.PrepareBandInput(
	State: WorkerState, UntexBuf: buffer, UntexBytes: number, TexBuf: buffer, TexBytes: number,
	ActiveWidth: number, ActiveHeight: number, BandSlice: buffer, BandZSlice: buffer?,
	BandStartY: number, BandEndY: number, BandInfoSlice: buffer?,
	SpriteBuf: buffer?, SpriteCount: number?, FieldPhase: number?
): TileRasterizerMath.BandRenderInput
	const BandInputCtx = State.BandInputCtx
	BandInputCtx.UntexBuf, BandInputCtx.UntexBytes = UntexBuf, UntexBytes
	BandInputCtx.TexBuf, BandInputCtx.TexBytes = TexBuf, TexBytes
	BandInputCtx.TextureBuffers = State.TextureBuffers
	BandInputCtx.TextureWidth, BandInputCtx.TextureHeight = State.TextureWidth, State.TextureHeight
	BandInputCtx.ActiveWidth, BandInputCtx.ActiveHeight = ActiveWidth, ActiveHeight
	BandInputCtx.BandPixelBuf, BandInputCtx.BandZBuf = BandSlice, BandZSlice
	BandInputCtx.BandStartY, BandInputCtx.BandEndY, BandInputCtx.BandInfoBuf = BandStartY, BandEndY, BandInfoSlice
	BandInputCtx.SpriteBuf, BandInputCtx.SpriteCount = SpriteBuf, SpriteCount or 0
	BandInputCtx.FieldPhase = FieldPhase
	return BandInputCtx
end

return ParallelWorkerHelper
