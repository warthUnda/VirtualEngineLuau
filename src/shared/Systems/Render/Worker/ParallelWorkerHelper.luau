--!strict
--!native
--!optimize 2

--[=[
	@class ParallelWorkerHelper
	Manages per-Actor worker state, zero-churn staging scratch/output buffers,
	4-slot band buffer pools, and rasterization input descriptors for `ParallelWorker`.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const RenderRoot = SharedFolder:WaitForChild("Systems"):WaitForChild("Render")

-- Libraries --
const RenderConfig = require(SharedFolder:WaitForChild("Configs"):WaitForChild("RenderConfig"))
const VerticeFile = require(RenderRoot:WaitForChild("Geometry"):WaitForChild("Vertice"):WaitForChild("VerticeFile"))
const TileRasterizerMath = require(RenderRoot:WaitForChild("Rasterizer"):WaitForChild("TileRasterizerMath"))
const WorkerScatterHelper = require(RenderRoot:WaitForChild("Rasterizer"):WaitForChild("WorkerScatterHelper"))
const RenderEntityStageHelper = require(RenderRoot:WaitForChild("Geometry"):WaitForChild("RenderStage"):WaitForChild("RenderEntityStageHelper"))
const TextureTable = require(RenderRoot:WaitForChild("Texture"):WaitForChild("TextureTable"))

-- Configs --
const MAX_WIDTH = RenderConfig.RenderWidth :: number
const MAX_HEIGHT = RenderConfig.RenderHeight :: number
const MAX_WORKERS = RenderConfig.MaxWorkerSlots :: number
const TEXTURE_SIZE = RenderConfig.TextureSize :: number
const UNTEXTURED_STRIDE = RenderConfig.UntexturedBufferLayoutSize :: number
const TEXTURED_STRIDE = RenderConfig.RenderBufferLayoutSize :: number
const MAX_STAGED_TRIS = math.max(
	RenderConfig.MinWorkerStagedTriangles,
	MAX_WIDTH * MAX_HEIGHT * RenderConfig.WorkerBufferMultiplier // RenderConfig.RenderBufferLayoutSize
) :: number
const CLIP_SCRATCH_BYTES = (RenderConfig.MaxClipPolygonVertices * 24) :: number
const BAND_POOL_SLOTS = 4 :: number
const STAGE_OUT_BUCKET_BYTES = 1024 :: number

export type WorkerState = {
	EmptyPayload: buffer, TextureWidth: number, TextureHeight: number,
	TextureBuffers: { [number]: buffer }, TargetEditableImage: EditableImage?,
	StageBuffersAllocated: boolean, CachedDiffBytes: number, PrevDiffOff: number, PrevDiffLen: number,
	NextBandPoolEvict: number, NextBandZPoolEvict: number,
	CachedDiffOut: buffer, StageRowWorkDiff: buffer,
	StageUntexTris: buffer, StageUntexBounds: buffer, StageTexTris: buffer, StageTexBounds: buffer,
	CachedStageOutUT: buffer, CachedStageOutUB: buffer, CachedStageOutTT: buffer, CachedStageOutTB: buffer,
	BandPoolBytes: { number }, BandPoolBufs: { buffer },
	BandZPoolBytes: { number }, BandZPoolBufs: { buffer },
	SliceCtx: RenderEntityStageHelper.EntitySlice,
	ScratchCtx: RenderEntityStageHelper.StageScratch,
	StageOutCtx: RenderEntityStageHelper.StageOutput,
	BandInputCtx: TileRasterizerMath.BandRenderInput,
	LocalRowToWorker: buffer,
	LocalScatterOutUT: { buffer }, LocalScatterOutUB: { number },
	LocalScatterOutTT: { buffer }, LocalScatterOutTB: { number },
	LocalScatterReq: WorkerScatterHelper.ScatterRequest,
	MeshFrameId: number, MeshRasterizedFrame: number, MeshSelfReady: boolean,
	MeshReceivedCount: number, MeshExpectedChunks: number,
	MeshBandStartY: number, MeshBandEndY: number, MeshWidth: number, MeshHeight: number,
	MeshShadowBuf: buffer, MeshShadowBytes: number, MeshSpriteBuf: buffer, MeshSpriteCount: number,
	MeshUntexBufs: { buffer }, MeshUntexBytes: { number },
	MeshTexBufs: { buffer }, MeshTexBytes: { number },
	MergedUntexBuf: buffer, MergedTexBuf: buffer,
}

-- Tables --
local ParallelWorkerHelper = {}

-- Local Functions --
local function acquireStageOutBuf(EmptyPayload: buffer, PrevBuf: buffer, NeededBytes: number): buffer
	if NeededBytes <= 0 then
		return EmptyPayload
	end
	const Bucket = STAGE_OUT_BUCKET_BYTES
		* ((NeededBytes + STAGE_OUT_BUCKET_BYTES - 1) // STAGE_OUT_BUCKET_BYTES) :: number
	const PrevLen = buffer.len(PrevBuf) :: number
	if PrevLen >= NeededBytes and PrevLen <= Bucket + STAGE_OUT_BUCKET_BYTES then
		return PrevBuf
	end
	return buffer.create(Bucket)
end

local function acquirePoolBuffer(
	PoolBytes: { number },
	PoolBufs: { buffer },
	EvictIdx: number,
	BandBytes: number
): (buffer, number)
	for Slot = 1, BAND_POOL_SLOTS do
		if PoolBytes[Slot] == BandBytes then
			return PoolBufs[Slot], EvictIdx
		end
	end
	const NextEvict = if EvictIdx >= BAND_POOL_SLOTS then 1 else EvictIdx + 1
	const NewBuf = buffer.create(BandBytes)
	PoolBytes[EvictIdx], PoolBufs[EvictIdx] = BandBytes, NewBuf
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
	const LocalRowToWorker = buffer.create(MAX_HEIGHT)
	const LocalScatterOutUT, LocalScatterOutTT = {} :: { buffer }, {} :: { buffer }
	const LocalScatterOutUB = table.create(MAX_WORKERS, 0) :: { number }
	const LocalScatterOutTB = table.create(MAX_WORKERS, 0) :: { number }
	return {
		EmptyPayload = EmptyPayload,
		TextureWidth = TEXTURE_SIZE,
		TextureHeight = TEXTURE_SIZE,
		TextureBuffers = TextureBuffers,
		TargetEditableImage = nil,
		StageBuffersAllocated = false,
		CachedDiffBytes = 0,
		PrevDiffOff = 0,
		PrevDiffLen = 0,
		NextBandPoolEvict = 1,
		NextBandZPoolEvict = 1,
		CachedDiffOut = EmptyPayload,
		StageRowWorkDiff = EmptyPayload,
		StageUntexTris = EmptyPayload,
		StageUntexBounds = EmptyPayload,
		StageTexTris = EmptyPayload,
		StageTexBounds = EmptyPayload,
		CachedStageOutUT = EmptyPayload,
		CachedStageOutUB = EmptyPayload,
		CachedStageOutTT = EmptyPayload,
		CachedStageOutTB = EmptyPayload,
		BandPoolBytes = table.create(BAND_POOL_SLOTS, 0),
		BandPoolBufs = table.create(BAND_POOL_SLOTS, EmptyPayload),
		BandZPoolBytes = table.create(BAND_POOL_SLOTS, 0),
		BandZPoolBufs = table.create(BAND_POOL_SLOTS, EmptyPayload),
		SliceCtx = {
			Count = 0, PosBuf = EmptyPayload, SizeBuf = EmptyPayload,
			DirBuf = EmptyPayload, VisBuf = EmptyPayload, PropBuf = EmptyPayload,
		},
		ScratchCtx = {
			ScreenVertices = EmptyPayload, ProjectedShapeVerts = EmptyPayload,
			ProjectedVertices = EmptyPayload, ClipBufferA = EmptyPayload, ClipBufferB = EmptyPayload,
		},
		StageOutCtx = {
			UntexTris = EmptyPayload, UntexBounds = EmptyPayload, UntexCount = 0, MaxUntex = MAX_STAGED_TRIS,
			TexTris = EmptyPayload, TexBounds = EmptyPayload, TexCount = 0, MaxTex = MAX_STAGED_TRIS,
			RowWorkDiff = EmptyPayload,
		},
		BandInputCtx = {
			UntexBuf = EmptyPayload, UntexBytes = 0, TexBuf = EmptyPayload, TexBytes = 0,
			TextureBuffers = TextureBuffers, TextureWidth = TEXTURE_SIZE, TextureHeight = TEXTURE_SIZE,
			ActiveWidth = MAX_WIDTH, ActiveHeight = MAX_HEIGHT,
			BandPixelBuf = EmptyPayload, BandZBuf = nil, BandStartY = 0, BandEndY = 0,
		},
		LocalRowToWorker = LocalRowToWorker,
		LocalScatterOutUT = LocalScatterOutUT, LocalScatterOutUB = LocalScatterOutUB,
		LocalScatterOutTT = LocalScatterOutTT, LocalScatterOutTB = LocalScatterOutTB,
		LocalScatterReq = {
			ChunkUntexTris = { EmptyPayload }, ChunkUntexBounds = { EmptyPayload }, ChunkUntexCounts = { 0 },
			ChunkTexTris = { EmptyPayload }, ChunkTexBounds = { EmptyPayload }, ChunkTexCounts = { 0 },
			ChunkCount = 1, RowToWorker = LocalRowToWorker, ActiveHeight = MAX_HEIGHT, WorkerCount = 1,
			OutUntexSlices = LocalScatterOutUT, OutUntexBytes = LocalScatterOutUB,
			OutTexSlices = LocalScatterOutTT, OutTexBytes = LocalScatterOutTB,
		},
		MeshFrameId = 0, MeshRasterizedFrame = 0, MeshSelfReady = false,
		MeshReceivedCount = 0, MeshExpectedChunks = 0,
		MeshBandStartY = 0, MeshBandEndY = -1, MeshWidth = MAX_WIDTH, MeshHeight = MAX_HEIGHT,
		MeshShadowBuf = EmptyPayload, MeshShadowBytes = 0, MeshSpriteBuf = EmptyPayload, MeshSpriteCount = 0,
		MeshUntexBufs = {} :: { buffer }, MeshUntexBytes = table.create(MAX_WORKERS, 0) :: { number },
		MeshTexBufs = {} :: { buffer }, MeshTexBytes = table.create(MAX_WORKERS, 0) :: { number },
		MergedUntexBuf = EmptyPayload, MergedTexBuf = EmptyPayload,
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
	State: WorkerState,
	PosSlice: buffer,
	SizeSlice: buffer,
	DirSlice: buffer,
	VisSlice: buffer,
	PropSlice: buffer,
	ChunkEntityCount: number,
	CamHeight: number
): number
	if not State.StageBuffersAllocated then
		State.StageBuffersAllocated = true
		State.StageUntexTris = buffer.create(MAX_STAGED_TRIS * UNTEXTURED_STRIDE)
		State.StageUntexBounds = buffer.create(MAX_STAGED_TRIS * 4)
		State.StageTexTris = buffer.create(MAX_STAGED_TRIS * TEXTURED_STRIDE)
		State.StageTexBounds = buffer.create(MAX_STAGED_TRIS * 4)
		State.StageRowWorkDiff = buffer.create((MAX_HEIGHT + 1) * 4)

		const ScratchCtx = State.ScratchCtx
		ScratchCtx.ScreenVertices = buffer.create(VerticeFile.MaxShapeVertices * 12)
		ScratchCtx.ProjectedShapeVerts = buffer.create(VerticeFile.MaxShapeVertices * 12)
		ScratchCtx.ProjectedVertices = buffer.create(CLIP_SCRATCH_BYTES)
		ScratchCtx.ClipBufferA = buffer.create(CLIP_SCRATCH_BYTES)
		ScratchCtx.ClipBufferB = buffer.create(CLIP_SCRATCH_BYTES)

		const StageOutCtx = State.StageOutCtx
		StageOutCtx.UntexTris, StageOutCtx.UntexBounds = State.StageUntexTris, State.StageUntexBounds
		StageOutCtx.TexTris, StageOutCtx.TexBounds = State.StageTexTris, State.StageTexBounds
		StageOutCtx.RowWorkDiff = State.StageRowWorkDiff
	end

	const DiffBytes = (CamHeight + 1) * 4 :: number
	buffer.fill(State.StageRowWorkDiff, 0, 0, DiffBytes)

	const SliceCtx = State.SliceCtx
	SliceCtx.Count = ChunkEntityCount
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
	@return (buffer, buffer, buffer, buffer, buffer, number, number) -- `(UntexTrisOut, UntexBoundsOut, TexTrisOut, TexBoundsOut, DiffOut, MinRow, MaxRow)`.
]=]
function ParallelWorkerHelper.PackStageOutput(
	State: WorkerState,
	UntexCount: number,
	TexCount: number,
	DiffBytes: number
): (buffer, buffer, buffer, buffer, buffer, number, number)
	const EmptyPayload = State.EmptyPayload
	local UntexTrisOut, UntexBoundsOut = EmptyPayload, EmptyPayload
	if UntexCount > 0 then
		const UBytes, UBBytes = UntexCount * UNTEXTURED_STRIDE, UntexCount * 4
		State.CachedStageOutUT = acquireStageOutBuf(EmptyPayload, State.CachedStageOutUT, UBytes)
		State.CachedStageOutUB = acquireStageOutBuf(EmptyPayload, State.CachedStageOutUB, UBBytes)
		UntexTrisOut, UntexBoundsOut = State.CachedStageOutUT, State.CachedStageOutUB
		buffer.copy(UntexTrisOut, 0, State.StageUntexTris, 0, UBytes)
		buffer.copy(UntexBoundsOut, 0, State.StageUntexBounds, 0, UBBytes)
	end

	local TexTrisOut, TexBoundsOut = EmptyPayload, EmptyPayload
	if TexCount > 0 then
		const TBytes, TBBytes = TexCount * TEXTURED_STRIDE, TexCount * 4
		State.CachedStageOutTT = acquireStageOutBuf(EmptyPayload, State.CachedStageOutTT, TBytes)
		State.CachedStageOutTB = acquireStageOutBuf(EmptyPayload, State.CachedStageOutTB, TBBytes)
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

	const DiffBuf = State.StageRowWorkDiff
	const RowCount = DiffBytes // 4 :: number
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
	Acquires a pooled RGBA pixel slice and optional depth slice for a worker Y-band.
	@param State WorkerState -- Worker state table.
	@param BandBytes number -- Byte length of the band pixel/depth buffer.
	@param NeedsZBuffer boolean -- Whether billboard sprites require a band Z-buffer.
	@return (buffer, buffer?) -- `(BandSlice, BandZSlice)`.
]=]
function ParallelWorkerHelper.AcquireBandBuffers(
	State: WorkerState,
	BandBytes: number,
	NeedsZBuffer: boolean
): (buffer, buffer?)
	const BandSlice: buffer, NextBandEvict: number =
		acquirePoolBuffer(State.BandPoolBytes, State.BandPoolBufs, State.NextBandPoolEvict, BandBytes)
	State.NextBandPoolEvict = NextBandEvict

	local BandZSlice: buffer? = nil
	if NeedsZBuffer then
		const ZSlice: buffer, NextZEvict: number =
			acquirePoolBuffer(State.BandZPoolBytes, State.BandZPoolBufs, State.NextBandZPoolEvict, BandBytes)
		State.NextBandZPoolEvict = NextZEvict
		BandZSlice = ZSlice
	end
	return BandSlice, BandZSlice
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
	@return TileRasterizerMath.BandRenderInput -- Populated descriptor.
]=]
function ParallelWorkerHelper.PrepareBandInput(
	State: WorkerState,
	UntexBuf: buffer,
	UntexBytes: number,
	TexBuf: buffer,
	TexBytes: number,
	ActiveWidth: number,
	ActiveHeight: number,
	BandSlice: buffer,
	BandZSlice: buffer?,
	BandStartY: number,
	BandEndY: number
): TileRasterizerMath.BandRenderInput
	const BandInputCtx = State.BandInputCtx
	BandInputCtx.UntexBuf, BandInputCtx.UntexBytes = UntexBuf, UntexBytes
	BandInputCtx.TexBuf, BandInputCtx.TexBytes = TexBuf, TexBytes
	BandInputCtx.TextureBuffers = State.TextureBuffers
	BandInputCtx.TextureWidth, BandInputCtx.TextureHeight = State.TextureWidth, State.TextureHeight
	BandInputCtx.ActiveWidth, BandInputCtx.ActiveHeight = ActiveWidth, ActiveHeight
	BandInputCtx.BandPixelBuf, BandInputCtx.BandZBuf = BandSlice, BandZSlice
	BandInputCtx.BandStartY, BandInputCtx.BandEndY = BandStartY, BandEndY
	return BandInputCtx
end

--[=[
	Packs only the active row-work diff range `(DiffOut, MinRow, MaxRow)` without copying staged triangles.
]=]
function ParallelWorkerHelper.PackDiffOnly(State: WorkerState, DiffBytes: number): (buffer, number, number)
	if DiffBytes ~= State.CachedDiffBytes then
		State.CachedDiffOut, State.CachedDiffBytes = buffer.create(DiffBytes), DiffBytes
		State.PrevDiffOff, State.PrevDiffLen = 0, 0
	elseif State.PrevDiffLen > 0 then
		buffer.fill(State.CachedDiffOut, State.PrevDiffOff, 0, State.PrevDiffLen)
		State.PrevDiffLen = 0
	end
	const DiffBuf = State.StageRowWorkDiff
	const RowCount = DiffBytes // 4 :: number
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
	return State.CachedDiffOut, MinRow, MaxRow
end

--[=[
	Scatters this worker's locally staged triangles into per-worker slices using historical `BandMetaBuf`.
]=]
function ParallelWorkerHelper.ScatterLocalStage(
	State: WorkerState, UntexCount: number, TexCount: number, BandMetaBuf: buffer, SelfIdx: number
): (number, number, number, number)
	const WorkerCount = buffer.readu16(BandMetaBuf, 0) :: number
	const ActiveHeight = buffer.readu16(BandMetaBuf, 2) :: number
	const SelfOff = 4 + (SelfIdx - 1) * 4 :: number
	const SelfStartY, SelfEndY = buffer.readi16(BandMetaBuf, SelfOff), buffer.readi16(BandMetaBuf, SelfOff + 2)
	buffer.copy(State.LocalRowToWorker, 0, BandMetaBuf, 4 + WorkerCount * 4, ActiveHeight)

	const Req = State.LocalScatterReq
	Req.ChunkUntexTris[1], Req.ChunkUntexBounds[1], Req.ChunkUntexCounts[1] = State.StageUntexTris, State.StageUntexBounds, UntexCount
	Req.ChunkTexTris[1], Req.ChunkTexBounds[1], Req.ChunkTexCounts[1] = State.StageTexTris, State.StageTexBounds, TexCount
	Req.ChunkCount, Req.ActiveHeight, Req.WorkerCount = 1, ActiveHeight, WorkerCount
	WorkerScatterHelper.ScatterDualChunksToWorkers(Req)
	return WorkerCount, ActiveHeight, SelfStartY, SelfEndY
end

--[=[
	Concatenates incoming peer band slices (plus pre-scattered shadows) in deterministic order `1..ExpectedChunks`.
]=]
function ParallelWorkerHelper.MergeMeshBandSlices(State: WorkerState): (buffer, number, buffer, number)
	const Expected = State.MeshExpectedChunks :: number
	const UBufs, UBytes = State.MeshUntexBufs, State.MeshUntexBytes
	const TBufs, TBytes = State.MeshTexBufs, State.MeshTexBytes
	local TotalU = State.MeshShadowBytes :: number
	local TotalT = 0 :: number
	for i = 1, Expected do
		TotalU += UBytes[i]
		TotalT += TBytes[i]
	end
	State.MergedUntexBuf = acquireStageOutBuf(State.EmptyPayload, State.MergedUntexBuf, TotalU)
	State.MergedTexBuf = acquireStageOutBuf(State.EmptyPayload, State.MergedTexBuf, TotalT)
	const OutU, OutT = State.MergedUntexBuf, State.MergedTexBuf
	local CurU, CurT = 0, 0
	for i = 1, Expected do
		const UB = UBytes[i] :: number
		if UB > 0 then
			buffer.copy(OutU, CurU, UBufs[i], 0, UB)
			CurU += UB
		end
		const TB = TBytes[i] :: number
		if TB > 0 then
			buffer.copy(OutT, CurT, TBufs[i], 0, TB)
			CurT += TB
		end
	end
	if State.MeshShadowBytes > 0 then
		buffer.copy(OutU, CurU, State.MeshShadowBuf, 0, State.MeshShadowBytes)
	end
	return OutU, TotalU, OutT, TotalT
end

return ParallelWorkerHelper
