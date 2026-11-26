--!strict
--!native
--!optimize 2

--[=[
	@class WorkerPartitionHelper
	Scanline cost recording, dynamic equal-cost band partitioning, adaptive per-worker
	timing weights, and dual-stream front-to-back chunk scattering with run coalescing.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage")

-- Libraries --
const SystemsConfigs = require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("SystemsConfigs"))

-- Configs --
const RENDER_BUFFER_LAYOUT_SIZE = SystemsConfigs.RenderBufferLayoutSize :: number
const UNTEXTURED_STRIDE = (SystemsConfigs.UntexturedBufferLayoutSize or 32) :: number
const TEXTURED_STRIDE = (SystemsConfigs.RenderBufferLayoutSize or 64) :: number
const TILE_SIZE = (SystemsConfigs.RasterTileSize or 16) :: number
const SCATTER_BUCKET_BYTES = 4096 :: number
const MAX_WORKER_SLOTS = (SystemsConfigs.MaxWorkerSlots or 16) :: number
const STAGE_WEIGHTED_MIN_ENTITIES = (SystemsConfigs.StageWeightedMinEntities or 9) :: number
const STAGE_FIRST_WORKER_SHARE = (SystemsConfigs.StageFirstWorkerShare or 0.30) :: number
const UNTEX_SPAN_WEIGHT = (SystemsConfigs.UntexturedRowSpanWeight or 1) :: number
const UNTEX_BASE_COST = (SystemsConfigs.UntexturedRowBaseCost or 28) :: number
const TEX_SPAN_WEIGHT = (SystemsConfigs.TexturedRowSpanWeight or 2) :: number
const TEX_BASE_COST = (SystemsConfigs.TexturedRowBaseCost or 20) :: number
const EMPTY_ROW_WORK_DIVISOR = (SystemsConfigs.EmptyRowWorkDivisor or 8) :: number
const ADAPTIVE_BAND_GAIN = (SystemsConfigs.AdaptiveBandGain or 0.15) :: number
const ADAPTIVE_BAND_ERROR_CLAMP = (SystemsConfigs.AdaptiveBandErrorClamp or 0.5) :: number
const ADAPTIVE_BAND_MIN_WEIGHT = (SystemsConfigs.AdaptiveBandMinWeight or 0.12) :: number
const ADAPTIVE_BAND_MAX_WEIGHT = (SystemsConfigs.AdaptiveBandMaxWeight or 0.65) :: number

export type ScatterRequest = {
	ChunkUntexTris: { buffer },
	ChunkUntexBounds: { buffer },
	ChunkUntexCounts: { number },
	ChunkTexTris: { buffer },
	ChunkTexBounds: { buffer },
	ChunkTexCounts: { number },
	ChunkCount: number,
	RowToWorker: buffer,
	ActiveHeight: number,
	WorkerCount: number,
	OutUntexSlices: { buffer },
	OutUntexBytes: { number },
	OutTexSlices: { buffer },
	OutTexBytes: { number },
}

-- Buffers
const EmptySlice = buffer.create(0) :: buffer
local UntexRangeTags = buffer.create(16384) :: buffer
local TexRangeTags = buffer.create(16384) :: buffer

-- Tables --
const WriteUntexOff = table.create(MAX_WORKER_SLOTS, 0) :: { number }
const WriteTexOff = table.create(MAX_WORKER_SLOTS, 0) :: { number }
local WorkerPartitionHelper = {}

-- Local Functions --

local function ensureTagCapacity(TagBuf: buffer, Needed: number): buffer
	if buffer.len(TagBuf) >= Needed then
		return TagBuf
	end
	local NextCap = math.max(16384, buffer.len(TagBuf)) :: number
	while NextCap < Needed do
		NextCap *= 2
	end
	return buffer.create(NextCap)
end

local function acquireBucketedSlice(PrevSlice: buffer?, ByteLen: number): buffer
	if ByteLen <= 0 then
		return EmptySlice
	end
	const BucketLen = ((ByteLen + SCATTER_BUCKET_BYTES - 1) // SCATTER_BUCKET_BYTES) * SCATTER_BUCKET_BYTES :: number
	if PrevSlice ~= nil then
		const PrevLen = buffer.len(PrevSlice) :: number
		if PrevLen >= ByteLen and PrevLen <= BucketLen * 2 then
			return PrevSlice
		end
	end
	return buffer.create(BucketLen)
end

-- Functions --
-- ============================================================================
-- 1. PREFIX-SUM SCANLINE COST RECORDING & DYNAMIC BAND PARTITIONING
-- ============================================================================

--[=[
	Records a triangle's per-row scanline cost delta into the RowWorkDiff prefix-sum difference buffer.
	@param RowWorkDiff buffer -- Int32 difference array sized `(Height + 1) * 4` bytes.
	@param MinX number -- Clamped inclusive minimum screen X coordinate.
	@param MaxX number -- Clamped inclusive maximum screen X coordinate.
	@param MinY number -- Clamped inclusive minimum screen Y scanline.
	@param MaxY number -- Clamped inclusive maximum screen Y scanline.
	@param TextureId number -- Texture ID (`0` for untextured, `> 0` for textured).
]=]
function WorkerPartitionHelper.RecordTriangleRowWork(
	RowWorkDiff: buffer,
	MinX: number, MaxX: number,
	MinY: number, MaxY: number,
	TextureId: number
)
	const MaxRow = (buffer.len(RowWorkDiff) // 4) - 2 :: number
	if MaxRow < 0 or MinX > MaxX then
		return
	end
	const ClampedMinY = math.max(0, MinY) :: number
	const ClampedMaxY = math.min(MaxRow, MaxY) :: number
	if ClampedMinY > ClampedMaxY then
		return
	end
	const HalfSpan = math.max(1, MaxX - MinX + 1) * 0.5 :: number
	const RowCost = if TextureId > 0
		then math.floor(HalfSpan * TEX_SPAN_WEIGHT + TEX_BASE_COST)
		else math.floor(HalfSpan * UNTEX_SPAN_WEIGHT + UNTEX_BASE_COST) :: number
	const StartOffset = ClampedMinY * 4 :: number
	const EndAfterOffset = (ClampedMaxY + 1) * 4 :: number
	buffer.writei32(RowWorkDiff, StartOffset, buffer.readi32(RowWorkDiff, StartOffset) + RowCost)
	buffer.writei32(RowWorkDiff, EndAfterOffset, buffer.readi32(RowWorkDiff, EndAfterOffset) - RowCost)
end

--[=[
	Computes front-weighted Pass-1 entity chunk sizes across available parallel workers.
	@param EntityCount number -- Total active entities to distribute.
	@param WorkerCount number -- Number of active worker Actors.
	@param OutCounts { number } -- Pre-allocated output array populated with per-worker chunk sizes.
	@return number -- Number of active chunks populated (`0 .. WorkerCount`).
]=]
function WorkerPartitionHelper.ComputeStageChunkCounts(
	EntityCount: number,
	WorkerCount: number,
	OutCounts: { number }
): number
	if EntityCount <= 0 or WorkerCount <= 0 then
		return 0
	end
	if WorkerCount == 3 and EntityCount >= STAGE_WEIGHTED_MIN_ENTITIES then
		const FirstCount = math.max(1, math.floor(EntityCount * STAGE_FIRST_WORKER_SHARE)) :: number
		const Remaining = EntityCount - FirstCount :: number
		const SecondCount = math.ceil(Remaining * 0.5) :: number
		OutCounts[1] = FirstCount
		OutCounts[2] = SecondCount
		OutCounts[3] = Remaining - SecondCount
		return 3
	end

	const BaseSize = math.ceil(EntityCount / WorkerCount) :: number
	local Dispatched = 0 :: number
	local Assigned = 0 :: number
	for _ = 1, WorkerCount do
		if Assigned >= EntityCount then
			break
		end
		const Count = math.min(BaseSize, EntityCount - Assigned) :: number
		Dispatched += 1
		OutCounts[Dispatched] = Count
		Assigned += Count
	end
	return Dispatched
end

--[=[
	Adjusts normalized per-worker band share weights using proportional feedback from previous frame raster CPU times.
	@param Weights { number } -- Mutable normalized worker band weights.
	@param WorkerCpuTimes { number } -- Measured Pass-2 rasterization CPU durations per worker.
	@param WorkerCount number -- Active worker count.
]=]
function WorkerPartitionHelper.UpdateAdaptiveBandWeights(
	Weights: { number },
	WorkerCpuTimes: { number },
	WorkerCount: number
)
	if WorkerCount <= 1 then
		return
	end
	local TotalTime = 0 :: number
	for w = 1, WorkerCount do
		TotalTime += WorkerCpuTimes[w] or 0
	end
	const MeanTime = TotalTime / WorkerCount :: number
	if MeanTime <= 1e-6 then
		return
	end
	const InvMean = 1 / MeanTime :: number
	local WeightSum = 0 :: number
	for w = 1, WorkerCount do
		const CpuTime = WorkerCpuTimes[w] or MeanTime :: number
		const RatioErr = math.clamp((MeanTime - CpuTime) * InvMean, -ADAPTIVE_BAND_ERROR_CLAMP, ADAPTIVE_BAND_ERROR_CLAMP) :: number
		const NextWeight = math.clamp(
			(Weights[w] or (1 / WorkerCount)) * (1 + ADAPTIVE_BAND_GAIN * RatioErr),
			ADAPTIVE_BAND_MIN_WEIGHT,
			ADAPTIVE_BAND_MAX_WEIGHT
		) :: number
		Weights[w] = NextWeight
		WeightSum += NextWeight
	end
	const InvWeightSum = 1 / WeightSum :: number
	for w = 1, WorkerCount do
		Weights[w] *= InvWeightSum
	end
end

--[=[
	Integrates `RowWorkDiff` into cumulative scanline work and partitions active scanlines across workers.
	When `PrevMinY`/`PrevMaxY` are provided, only the dirty union `[min(CurMinY, PrevMinY) .. max(CurMaxY, PrevMaxY)]`
	is partitioned, skipping unchanged sky rows; when `TileAlign` is true and the span is tall enough, band splits
	align to `TILE_SIZE` multiples to avoid partial tile rows and stabilize worker band heights.
	@param RowWorkDiff buffer -- Int32 per-row work difference buffer (cleared to zero in-place).
	@param CumulativeWork buffer -- Scratch u32 cumulative scanline cost buffer.
	@param RowToWorker buffer -- Output u8 scanline-to-worker lookup table.
	@param Height number -- Active frame height in scanlines.
	@param WorkerCount number -- Active parallel worker count.
	@param BandStarts { number } -- Output inclusive start Y per worker.
	@param BandEnds { number } -- Output inclusive end Y per worker.
	@param WorkerWeights { number }? -- Optional normalized adaptive per-worker work shares.
	@param PrevMinY number? -- Optional previous-frame inclusive dirty min Y for sky-skipping.
	@param PrevMaxY number? -- Optional previous-frame inclusive dirty max Y for sky-skipping.
	@param TileAlign boolean? -- Optional flag snapping band splits to TILE_SIZE boundaries.
	@return (number, number) -- Current frame's inclusive `(CurMinY, CurMaxY)` rows with triangle work (`Height, -1` if empty).
]=]
function WorkerPartitionHelper.PartitionWorkerBands(
	RowWorkDiff: buffer,
	CumulativeWork: buffer,
	RowToWorker: buffer,
	Height: number,
	WorkerCount: number,
	BandStarts: { number },
	BandEnds: { number },
	WorkerWeights: { number }?,
	PrevMinY: number?,
	PrevMaxY: number?,
	TileAlign: boolean?
): (number, number)
	if Height <= 0 or WorkerCount <= 0 then
		return Height, -1
	end

	local RunningRowWork = 0 :: number
	local TotalTriWork = 0 :: number
	local CurMinY = Height :: number
	local CurMaxY = -1 :: number
	for RowY = 0, Height - 1 do
		const ByteOffset = RowY * 4 :: number
		RunningRowWork += buffer.readi32(RowWorkDiff, ByteOffset)
		buffer.writei32(RowWorkDiff, ByteOffset, 0)
		const RowTriCost = if RunningRowWork > 0 then RunningRowWork else 0 :: number
		if RowTriCost > 0 then
			if RowY < CurMinY then CurMinY = RowY end
			CurMaxY = RowY
		end
		TotalTriWork += RowTriCost
		buffer.writeu32(CumulativeWork, ByteOffset, RowTriCost)
	end
	buffer.writei32(RowWorkDiff, Height * 4, 0)

	local ActiveMinY = 0 :: number
	local ActiveMaxY = Height - 1 :: number
	if PrevMinY ~= nil and PrevMaxY ~= nil then
		ActiveMinY = math.max(0, math.min(CurMinY, PrevMinY))
		ActiveMaxY = math.min(Height - 1, math.max(CurMaxY, PrevMaxY))
		if ActiveMinY > ActiveMaxY then
			for WorkerIdx = 1, WorkerCount do
				BandStarts[WorkerIdx] = Height
				BandEnds[WorkerIdx] = Height - 1
			end
			buffer.fill(RowToWorker, 0, 0, Height)
			return CurMinY, CurMaxY
		end
		if TileAlign then
			ActiveMinY = (ActiveMinY // TILE_SIZE) * TILE_SIZE
			ActiveMaxY = math.min(Height - 1, ((ActiveMaxY // TILE_SIZE) + 1) * TILE_SIZE - 1)
		end
	end

	if ActiveMinY > 0 then
		buffer.fill(RowToWorker, 0, 0, ActiveMinY)
	end
	if ActiveMaxY < Height - 1 then
		buffer.fill(RowToWorker, ActiveMaxY + 1, 0, Height - 1 - ActiveMaxY)
	end

	const ActiveSpan = ActiveMaxY - ActiveMinY + 1 :: number
	if WorkerCount == 1 then
		BandStarts[1] = ActiveMinY
		BandEnds[1] = ActiveMaxY
		buffer.fill(RowToWorker, ActiveMinY, 1, ActiveSpan)
		return CurMinY, CurMaxY
	end

	if TotalTriWork <= 0 then
		const UniformBandHeight = math.ceil(ActiveSpan / WorkerCount) :: number
		local CurrentStart = ActiveMinY :: number
		for WorkerIdx = 1, WorkerCount do
			if CurrentStart > ActiveMaxY then
				BandStarts[WorkerIdx] = Height
				BandEnds[WorkerIdx] = Height - 1
				continue
			end
			const RemainingWorkers = WorkerCount - WorkerIdx :: number
			const MaxEndRow = math.max(CurrentStart, ActiveMaxY - RemainingWorkers) :: number
			const EndRow = if WorkerIdx == WorkerCount
				then ActiveMaxY
				else math.min(CurrentStart + UniformBandHeight - 1, MaxEndRow) :: number
			BandStarts[WorkerIdx] = CurrentStart
			BandEnds[WorkerIdx] = EndRow
			buffer.fill(RowToWorker, CurrentStart, WorkerIdx, EndRow - CurrentStart + 1)
			CurrentStart = EndRow + 1
		end
		return CurMinY, CurMaxY
	end

	const BaseRowCost = math.max(1, TotalTriWork // (ActiveSpan * EMPTY_ROW_WORK_DIVISOR)) :: number
	local TotalWork = 0 :: number
	for RowY = ActiveMinY, ActiveMaxY do
		const ByteOffset = RowY * 4 :: number
		TotalWork += buffer.readu32(CumulativeWork, ByteOffset) + BaseRowCost
		buffer.writeu32(CumulativeWork, ByteOffset, TotalWork)
	end

	const UseTileAlign = (TileAlign == true and ActiveSpan >= WorkerCount * TILE_SIZE * 2) :: boolean
	local CurrentRow = ActiveMinY :: number
	local CumulativeShare = 0 :: number
	for WorkerIdx = 1, WorkerCount - 1 do
		if CurrentRow > ActiveMaxY then
			BandStarts[WorkerIdx] = Height
			BandEnds[WorkerIdx] = Height - 1
			continue
		end
		const RemainingWorkers = WorkerCount - WorkerIdx :: number
		const MaxEndRow = math.max(CurrentRow, ActiveMaxY - RemainingWorkers) :: number
		local TargetWork: number
		if WorkerWeights ~= nil then
			CumulativeShare += WorkerWeights[WorkerIdx] or (1 / WorkerCount)
			TargetWork = TotalWork * CumulativeShare
		else
			TargetWork = (TotalWork * WorkerIdx) / WorkerCount
		end

		local SplitRow = CurrentRow :: number
		while SplitRow < MaxEndRow and buffer.readu32(CumulativeWork, SplitRow * 4) < TargetWork do
			SplitRow += 1
		end
		if SplitRow > CurrentRow then
			const PreviousCumulative = buffer.readu32(CumulativeWork, (SplitRow - 1) * 4) :: number
			const CurrentCumulative = buffer.readu32(CumulativeWork, SplitRow * 4) :: number
			if (TargetWork - PreviousCumulative) < (CurrentCumulative - TargetWork) then
				SplitRow -= 1
			end
		end

		if UseTileAlign then
			const SnappedNextStart = ((SplitRow + 1 + TILE_SIZE // 2) // TILE_SIZE) * TILE_SIZE :: number
			const SnappedEnd = math.clamp(SnappedNextStart - 1, CurrentRow, MaxEndRow) :: number
			if SnappedEnd >= CurrentRow + TILE_SIZE - 1 or SnappedEnd == MaxEndRow then
				SplitRow = SnappedEnd
			end
		end

		BandStarts[WorkerIdx] = CurrentRow
		BandEnds[WorkerIdx] = SplitRow
		buffer.fill(RowToWorker, CurrentRow, WorkerIdx, SplitRow - CurrentRow + 1)
		CurrentRow = SplitRow + 1
	end

	BandStarts[WorkerCount] = CurrentRow
	BandEnds[WorkerCount] = ActiveMaxY
	if CurrentRow <= ActiveMaxY then
		buffer.fill(RowToWorker, CurrentRow, WorkerCount, ActiveMaxY - CurrentRow + 1)
	else
		BandStarts[WorkerCount] = Height
		BandEnds[WorkerCount] = Height - 1
	end

	return CurMinY, CurMaxY
end

-- ============================================================================
-- 2. FRONT-TO-BACK DUAL-STREAM CHUNK SCATTER & LEGACY BATCH DISPATCH
-- ============================================================================

--[=[
	Scatters per-chunk untextured and textured staged triangles in strict chunk order (`1..ChunkCount`)
	into exact-sized per-worker slice buffers with contiguous single-worker run coalescing.
	@param Req ScatterRequest -- Input chunk streams and per-worker output slice tables.
]=]
function WorkerPartitionHelper.ScatterDualChunksToWorkers(Req: ScatterRequest)
	const ChunkUntexTris, ChunkUntexBounds, ChunkUntexCounts = Req.ChunkUntexTris, Req.ChunkUntexBounds, Req.ChunkUntexCounts
	const ChunkTexTris, ChunkTexBounds, ChunkTexCounts = Req.ChunkTexTris, Req.ChunkTexBounds, Req.ChunkTexCounts
	const ChunkCount = Req.ChunkCount :: number
	const RowToWorker = Req.RowToWorker :: buffer
	const WorkerCount = Req.WorkerCount :: number
	const OutUntexSlices, OutUntexBytes = Req.OutUntexSlices, Req.OutUntexBytes
	const OutTexSlices, OutTexBytes = Req.OutTexSlices, Req.OutTexBytes

	const MaxRow = math.min(Req.ActiveHeight - 1, buffer.len(RowToWorker) - 1) :: number
	for w = 1, WorkerCount do
		OutUntexBytes[w] = 0
		OutTexBytes[w] = 0
	end

	if MaxRow < 0 then
		for w = 1, WorkerCount do
			OutUntexSlices[w] = EmptySlice
			OutTexSlices[w] = EmptySlice
		end
		return
	end

	local TotalUntexTris = 0 :: number
	local TotalTexTris = 0 :: number
	for c = 1, ChunkCount do
		TotalUntexTris += ChunkUntexCounts[c]
		TotalTexTris += ChunkTexCounts[c]
	end
	const UsePackedTags = (WorkerCount <= 15) :: boolean
	if UsePackedTags then
		if TotalUntexTris > 0 then UntexRangeTags = ensureTagCapacity(UntexRangeTags, TotalUntexTris) end
		if TotalTexTris > 0 then TexRangeTags = ensureTagCapacity(TexRangeTags, TotalTexTris) end
	end
	const UTags, TTags = UntexRangeTags, TexRangeTags

	local UTagCursor = 0 :: number
	local TTagCursor = 0 :: number
	for c = 1, ChunkCount do
		const UCount, UBounds = ChunkUntexCounts[c], ChunkUntexBounds[c]
		for t = 0, UCount - 1 do
			const BOff = t * 4 :: number
			const FirstW = buffer.readu8(RowToWorker, math.min(buffer.readu16(UBounds, BOff), MaxRow)) :: number
			const LastW = buffer.readu8(RowToWorker, math.min(buffer.readu16(UBounds, BOff + 2), MaxRow)) :: number
			if FirstW > 0 and LastW >= FirstW then
				if UsePackedTags then
					buffer.writeu8(UTags, UTagCursor + t, bit32.bor(bit32.lshift(FirstW, 4), LastW))
				end
				for w = FirstW, LastW do OutUntexBytes[w] += UNTEXTURED_STRIDE end
			elseif UsePackedTags then
				buffer.writeu8(UTags, UTagCursor + t, 0)
			end
		end
		UTagCursor += UCount

		const TCount, TBounds = ChunkTexCounts[c], ChunkTexBounds[c]
		for t = 0, TCount - 1 do
			const BOff = t * 4 :: number
			const FirstW = buffer.readu8(RowToWorker, math.min(buffer.readu16(TBounds, BOff), MaxRow)) :: number
			const LastW = buffer.readu8(RowToWorker, math.min(buffer.readu16(TBounds, BOff + 2), MaxRow)) :: number
			if FirstW > 0 and LastW >= FirstW then
				if UsePackedTags then
					buffer.writeu8(TTags, TTagCursor + t, bit32.bor(bit32.lshift(FirstW, 4), LastW))
				end
				for w = FirstW, LastW do OutTexBytes[w] += TEXTURED_STRIDE end
			elseif UsePackedTags then
				buffer.writeu8(TTags, TTagCursor + t, 0)
			end
		end
		TTagCursor += TCount
	end

	for w = 1, WorkerCount do
		WriteUntexOff[w] = 0
		WriteTexOff[w] = 0
		OutUntexSlices[w] = acquireBucketedSlice(OutUntexSlices[w], OutUntexBytes[w])
		OutTexSlices[w] = acquireBucketedSlice(OutTexSlices[w], OutTexBytes[w])
	end

	UTagCursor = 0
	TTagCursor = 0
	for c = 1, ChunkCount do
		const UCount, UTris, UBounds = ChunkUntexCounts[c], ChunkUntexTris[c], ChunkUntexBounds[c]
		local t = 0 :: number
		while t < UCount do
			local FirstW: number, LastW: number
			if UsePackedTags then
				const Tag = buffer.readu8(UTags, UTagCursor + t) :: number
				FirstW = bit32.rshift(Tag, 4)
				LastW = bit32.band(Tag, 15)
				if FirstW > 0 and FirstW == LastW then
					local RunEnd = t + 1 :: number
					while RunEnd < UCount and buffer.readu8(UTags, UTagCursor + RunEnd) == Tag do
						RunEnd += 1
					end
					const RunBytes = (RunEnd - t) * UNTEXTURED_STRIDE :: number
					const DstOff = WriteUntexOff[FirstW] :: number
					WriteUntexOff[FirstW] = DstOff + RunBytes
					buffer.copy(OutUntexSlices[FirstW], DstOff, UTris, t * UNTEXTURED_STRIDE, RunBytes)
					t = RunEnd
					continue
				end
			else
				const BOff = t * 4 :: number
				FirstW = buffer.readu8(RowToWorker, math.min(buffer.readu16(UBounds, BOff), MaxRow))
				LastW = buffer.readu8(RowToWorker, math.min(buffer.readu16(UBounds, BOff + 2), MaxRow))
				if FirstW > 0 and FirstW == LastW then
					local RunEnd = t + 1 :: number
					while RunEnd < UCount do
						const NextBOff = RunEnd * 4 :: number
						const NW1 = buffer.readu8(RowToWorker, math.min(buffer.readu16(UBounds, NextBOff), MaxRow)) :: number
						const NW2 = buffer.readu8(RowToWorker, math.min(buffer.readu16(UBounds, NextBOff + 2), MaxRow)) :: number
						if NW1 ~= FirstW or NW2 ~= FirstW then break end
						RunEnd += 1
					end
					const RunBytes = (RunEnd - t) * UNTEXTURED_STRIDE :: number
					const DstOff = WriteUntexOff[FirstW] :: number
					WriteUntexOff[FirstW] = DstOff + RunBytes
					buffer.copy(OutUntexSlices[FirstW], DstOff, UTris, t * UNTEXTURED_STRIDE, RunBytes)
					t = RunEnd
					continue
				end
			end

			if FirstW > 0 and LastW > FirstW then
				const SrcOff = t * UNTEXTURED_STRIDE :: number
				for w = FirstW, LastW do
					const DstOff = WriteUntexOff[w] :: number
					WriteUntexOff[w] = DstOff + UNTEXTURED_STRIDE
					buffer.copy(OutUntexSlices[w], DstOff, UTris, SrcOff, UNTEXTURED_STRIDE)
				end
			end
			t += 1
		end
		UTagCursor += UCount

		const TCount, TTris, TBounds = ChunkTexCounts[c], ChunkTexTris[c], ChunkTexBounds[c]
		local ti = 0 :: number
		while ti < TCount do
			local FirstW: number, LastW: number
			if UsePackedTags then
				const Tag = buffer.readu8(TTags, TTagCursor + ti) :: number
				FirstW = bit32.rshift(Tag, 4)
				LastW = bit32.band(Tag, 15)
				if FirstW > 0 and FirstW == LastW then
					local RunEnd = ti + 1 :: number
					while RunEnd < TCount and buffer.readu8(TTags, TTagCursor + RunEnd) == Tag do
						RunEnd += 1
					end
					const RunBytes = (RunEnd - ti) * TEXTURED_STRIDE :: number
					const DstOff = WriteTexOff[FirstW] :: number
					WriteTexOff[FirstW] = DstOff + RunBytes
					buffer.copy(OutTexSlices[FirstW], DstOff, TTris, ti * TEXTURED_STRIDE, RunBytes)
					ti = RunEnd
					continue
				end
			else
				const BOff = ti * 4 :: number
				FirstW = buffer.readu8(RowToWorker, math.min(buffer.readu16(TBounds, BOff), MaxRow))
				LastW = buffer.readu8(RowToWorker, math.min(buffer.readu16(TBounds, BOff + 2), MaxRow))
				if FirstW > 0 and FirstW == LastW then
					local RunEnd = ti + 1 :: number
					while RunEnd < TCount do
						const NextBOff = RunEnd * 4 :: number
						const NW1 = buffer.readu8(RowToWorker, math.min(buffer.readu16(TBounds, NextBOff), MaxRow)) :: number
						const NW2 = buffer.readu8(RowToWorker, math.min(buffer.readu16(TBounds, NextBOff + 2), MaxRow)) :: number
						if NW1 ~= FirstW or NW2 ~= FirstW then break end
						RunEnd += 1
					end
					const RunBytes = (RunEnd - ti) * TEXTURED_STRIDE :: number
					const DstOff = WriteTexOff[FirstW] :: number
					WriteTexOff[FirstW] = DstOff + RunBytes
					buffer.copy(OutTexSlices[FirstW], DstOff, TTris, ti * TEXTURED_STRIDE, RunBytes)
					ti = RunEnd
					continue
				end
			end

			if FirstW > 0 and LastW > FirstW then
				const SrcOff = ti * TEXTURED_STRIDE :: number
				for w = FirstW, LastW do
					const DstOff = WriteTexOff[w] :: number
					WriteTexOff[w] = DstOff + TEXTURED_STRIDE
					buffer.copy(OutTexSlices[w], DstOff, TTris, SrcOff, TEXTURED_STRIDE)
				end
			end
			ti += 1
		end
		TTagCursor += TCount
	end
end

--[=[
	Scatters staged textured triangles from a single stream into fixed-capacity per-worker buffers.
	@param StagedTriangles buffer -- Packed staged triangle stream.
	@param StagedBounds buffer -- Packed u16 `[MinY, MaxY]` bounds stream.
	@param TriangleCount number -- Number of staged triangles.
	@param RowToWorker buffer -- U8 scanline-to-worker lookup buffer.
	@param WorkerOffsets { number } -- Mutable per-worker byte write cursors.
	@param BufferTable { buffer } -- Target per-worker buffers.
	@param WorkerBufferCapacity number -- Capacity ceiling in bytes per worker buffer.
	@param ActiveHeight number? -- Optional active screen height clamp.
]=]
function WorkerPartitionHelper.DispatchStagedTriangles(
	StagedTriangles: buffer,
	StagedBounds: buffer,
	TriangleCount: number,
	RowToWorker: buffer,
	WorkerOffsets: { number },
	BufferTable: { buffer },
	WorkerBufferCapacity: number,
	ActiveHeight: number?
)
	const BufferMaxRow = buffer.len(RowToWorker) - 1 :: number
	const MaxRow = if ActiveHeight ~= nil then math.min(ActiveHeight - 1, BufferMaxRow) else BufferMaxRow :: number
	if MaxRow < 0 or TriangleCount <= 0 then
		return
	end

	for TriangleIdx = 0, TriangleCount - 1 do
		const BoundsOffset = TriangleIdx * 4 :: number
		const MinY = math.min(buffer.readu16(StagedBounds, BoundsOffset), MaxRow) :: number
		const MaxY = math.min(buffer.readu16(StagedBounds, BoundsOffset + 2), MaxRow) :: number
		const FirstWorker = buffer.readu8(RowToWorker, MinY) :: number
		const LastWorker = buffer.readu8(RowToWorker, MaxY) :: number
		if FirstWorker == 0 or LastWorker < FirstWorker then
			continue
		end

		const SourceOffset = TriangleIdx * RENDER_BUFFER_LAYOUT_SIZE :: number
		for WorkerIdx = FirstWorker, LastWorker do
			const DestOffset = WorkerOffsets[WorkerIdx] :: number
			if DestOffset + RENDER_BUFFER_LAYOUT_SIZE > WorkerBufferCapacity then
				continue
			end
			WorkerOffsets[WorkerIdx] = DestOffset + RENDER_BUFFER_LAYOUT_SIZE
			buffer.copy(BufferTable[WorkerIdx], DestOffset, StagedTriangles, SourceOffset, RENDER_BUFFER_LAYOUT_SIZE)
		end
	end
end

return WorkerPartitionHelper
