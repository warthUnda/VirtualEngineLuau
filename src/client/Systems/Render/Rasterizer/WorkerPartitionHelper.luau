--!strict
--!optimize 2

--[=[
	@class WorkerPartitionHelper
	Scanline difference-array cost tracking, dirty-sky Y-band partitioning,
	adaptive worker weight balancing, and scatter delegation.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Libraries --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const RenderConfig = require(SharedFolder:WaitForChild("Configs"):WaitForChild("RenderConfig"))
const RenderingRep = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Render"):WaitForChild("RenderingRep"))
const WorkerScatterHelper = require(script.Parent:WaitForChild("WorkerScatterHelper"))
const WorkerQuadPartitionHelper = require(script.Parent:WaitForChild("WorkerQuadPartitionHelper"))

-- Configs --
const TILE_SIZE = RenderConfig.RasterTileSize :: number
const STAGE_WEIGHTED_MIN_ENTITIES = RenderConfig.StageWeightedMinEntities :: number
const STAGE_FRONT_WORKER_WEIGHT = 0.60 :: number
const STAGE_WORKER_WEIGHT_SPAN = 0.80 :: number
const UNTEX_SPAN_WEIGHT = RenderConfig.UntexturedRowSpanWeight :: number
const UNTEX_BASE_COST = RenderConfig.UntexturedRowBaseCost :: number
const TEX_SPAN_WEIGHT = RenderConfig.TexturedRowSpanWeight :: number
const TEX_BASE_COST = RenderConfig.TexturedRowBaseCost :: number
const EMPTY_ROW_WORK_DIVISOR = RenderConfig.EmptyRowWorkDivisor :: number
const ADAPTIVE_BAND_GAIN = RenderConfig.AdaptiveBandGain :: number
const ADAPTIVE_BAND_ERROR_CLAMP = RenderConfig.AdaptiveBandErrorClamp :: number
const ADAPTIVE_BAND_MIN_WEIGHT = RenderConfig.AdaptiveBandMinWeight :: number
const ADAPTIVE_BAND_MAX_WEIGHT = RenderConfig.AdaptiveBandMaxWeight :: number

export type ScatterRequest = WorkerScatterHelper.ScatterRequest

-- Tables --
local WorkerPartitionHelper = {
	ScatterDualChunksToWorkers = WorkerScatterHelper.ScatterDualChunksToWorkers,
}

-- Functions --
-- ============================================================================
-- 1. WORKER BAND PARTITIONING & WEIGHTING
-- ============================================================================

--[=[
	Records a triangle or sprite bounding box's odd-scanline workload into the `RowWorkDiff` difference buffer.
	@param RowWorkDiff buffer -- `(Height + 1) * 4` byte `i32` difference buffer.
	@param MinX number -- Clamped inclusive screen min X.
	@param MaxX number -- Clamped inclusive screen max X.
	@param MinY number -- Clamped inclusive screen min Y.
	@param MaxY number -- Clamped inclusive screen max Y.
	@param TextureId number -- Texture identifier (`> 0` for textured cost weights).
]=]
function WorkerPartitionHelper.RecordTriangleRowWork(
	RowWorkDiff: buffer,
	MinX: number, MaxX: number,
	MinY: number, MaxY: number,
	TextureId: number
)
	const MaxRow = (buffer.len(RowWorkDiff) // 4) - 2 :: number
	if MaxRow < 0 or MinX > MaxX then return end
	const ClampedMinY: number, ClampedMaxY: number = math.max(0, MinY), math.min(MaxRow, MaxY)
	const FirstOddY = bit32.bor(ClampedMinY, 1) :: number
	const LastOddY = (if bit32.band(ClampedMaxY, 1) == 1 then ClampedMaxY else ClampedMaxY - 1) :: number
	if FirstOddY > LastOddY then return end
	const HalfSpan = (math.max(1, MaxX - MinX + 1) * 0.5) :: number
	const RowCost = (if TextureId > 0
		then math.floor(HalfSpan * TEX_SPAN_WEIGHT + TEX_BASE_COST)
		else math.floor(HalfSpan * UNTEX_SPAN_WEIGHT + UNTEX_BASE_COST)) :: number
	const StartOffset: number, EndAfterOffset: number = FirstOddY * 4, (LastOddY + 1) * 4
	buffer.writei32(RowWorkDiff, StartOffset, buffer.readi32(RowWorkDiff, StartOffset) + RowCost)
	buffer.writei32(RowWorkDiff, EndAfterOffset, buffer.readi32(RowWorkDiff, EndAfterOffset) - RowCost)
end

--[=[
	Computes per-worker entity slice counts, ramping front-to-back chunk sizes (`0.60 .. 1.40`)
	for `WorkerCount >= 2` so near-camera clipping/subdivision load balances across workers.
	@param EntityCount number -- Total visible packed entities.
	@param WorkerCount number -- Available worker Actor count.
	@param OutCounts { number } -- Pre-allocated output count array (`1 .. Dispatched`).
	@param WorkerWeights { number }? -- Optional adaptive per-worker stage weight shares.
	@return number -- Number of active chunks to dispatch.
]=]
function WorkerPartitionHelper.ComputeStageChunkCounts(
	EntityCount: number, WorkerCount: number, OutCounts: { number }, WorkerWeights: { number }?
): number
	if EntityCount <= 0 or WorkerCount <= 0 then return 0 end
	if WorkerCount >= 2 and EntityCount >= math.max(STAGE_WEIGHTED_MIN_ENTITIES, WorkerCount * 2) then
		if WorkerWeights ~= nil then
			local Assigned: number, CumulativeShare: number = 0, 0
			for WorkerIdx = 1, WorkerCount - 1 do
				CumulativeShare += WorkerWeights[WorkerIdx] or (1 / WorkerCount)
				const TargetCum = math.floor(EntityCount * CumulativeShare + 0.5) :: number
				const ClampedCum = math.clamp(TargetCum, Assigned + 1, EntityCount - (WorkerCount - WorkerIdx)) :: number
				OutCounts[WorkerIdx] = ClampedCum - Assigned
				Assigned = ClampedCum
			end
			OutCounts[WorkerCount] = EntityCount - Assigned
			return WorkerCount
		end
		const InvDenom = 1 / (WorkerCount - 1) :: number
		const InvWorkers = 1 / WorkerCount :: number
		local Assigned: number, CumulativeWeight: number = 0, 0
		for WorkerIdx = 1, WorkerCount - 1 do
			CumulativeWeight += STAGE_FRONT_WORKER_WEIGHT + STAGE_WORKER_WEIGHT_SPAN * ((WorkerIdx - 1) * InvDenom)
			const TargetCum = math.floor(EntityCount * CumulativeWeight * InvWorkers + 0.5) :: number
			const ClampedCum = math.clamp(TargetCum, Assigned + 1, EntityCount - (WorkerCount - WorkerIdx)) :: number
			OutCounts[WorkerIdx] = ClampedCum - Assigned
			Assigned = ClampedCum
		end
		OutCounts[WorkerCount] = EntityCount - Assigned
		return WorkerCount
	end
	const BaseSize = math.ceil(EntityCount / WorkerCount) :: number
	local Dispatched: number, Assigned: number = 0, 0
	for _ = 1, WorkerCount do
		if Assigned >= EntityCount then break end
		const Count = math.min(BaseSize, EntityCount - Assigned) :: number
		Dispatched += 1
		OutCounts[Dispatched] = Count
		Assigned += Count
	end
	return Dispatched
end

--[=[
	Updates adaptive per-worker Y-band weights from measured parallel worker CPU timings.
	@param Weights { number } -- Normalized per-worker band weight shares (`1 .. WorkerCount`).
	@param WorkerCpuTimes { number } -- Measured CPU durations per worker (`1 .. WorkerCount`).
	@param WorkerCount number -- Active parallel worker Actor count.
]=]
function WorkerPartitionHelper.UpdateAdaptiveBandWeights(
	Weights: { number }, WorkerCpuTimes: { number }, WorkerCount: number
)
	if WorkerCount <= 1 then return end
	local TotalTime = 0 :: number
	for w = 1, WorkerCount do TotalTime += WorkerCpuTimes[w] end
	const MeanTime = TotalTime / WorkerCount :: number
	if MeanTime <= 1e-6 then return end
	const InvMean = 1 / MeanTime :: number
	local WeightSum = 0 :: number
	for w = 1, WorkerCount do
		const CpuTime = WorkerCpuTimes[w] :: number
		const RatioErr = math.clamp((MeanTime - CpuTime) * InvMean, -ADAPTIVE_BAND_ERROR_CLAMP, ADAPTIVE_BAND_ERROR_CLAMP) :: number
		const NextWeight = math.clamp(Weights[w] * (1 + ADAPTIVE_BAND_GAIN * RatioErr), ADAPTIVE_BAND_MIN_WEIGHT, ADAPTIVE_BAND_MAX_WEIGHT) :: number
		Weights[w] = NextWeight
		WeightSum += NextWeight
	end
	const InvWeightSum = 1 / WeightSum :: number
	for w = 1, WorkerCount do Weights[w] *= InvWeightSum end
end

--[=[
	Integrates `RowWorkDiff` into `CumulativeWork` and partitions `[0 .. Height - 1]` into worker Y-bands.
	@param RowWorkDiff buffer -- `(Height + 1) * 4` byte `i32` scanline work difference buffer (zeroed in place).
	@param CumulativeWork buffer -- Scratch `Height * 4` byte `u32` cumulative work buffer.
	@param RowToWorker buffer -- Output `u8` scanline-to-worker lookup table (`Height` bytes).
	@param Height number -- Active logical frame height in scanlines.
	@param WorkerCount number -- Active parallel worker Actor count.
	@param BandStarts { number } -- Output inclusive band start rows (`1 .. WorkerCount`).
	@param BandEnds { number } -- Output inclusive band end rows (`1 .. WorkerCount`).
	@param WorkerWeights { number }? -- Optional adaptive per-worker weight shares.
	@param PrevMinY number? -- Optional previous-frame dirty min Y for union sky skipping.
	@param PrevMaxY number? -- Optional previous-frame dirty max Y for union sky skipping.
	@param TileAlign boolean? -- Whether to snap band boundaries to `TILE_SIZE` multiples.
	@return (number, number) -- Current frame `(CurMinY, CurMaxY)` active dirty row bounds.
]=]
function WorkerPartitionHelper.PartitionWorkerBands(
	RowWorkDiff: buffer, CumulativeWork: buffer, RowToWorker: buffer,
	Height: number, WorkerCount: number,
	BandStarts: { number }, BandEnds: { number },
	WorkerWeights: { number }?, PrevMinY: number?, PrevMaxY: number?, TileAlign: boolean?, EmpiricalInfo: boolean?
): (number, number)
	if Height <= 0 or WorkerCount <= 0 then return Height, -1 end

	local RunningRowWork: number, TotalTriWork: number = 0, 0
	local CurMinY: number, CurMaxY: number = Height, -1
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

	local ActiveMinY: number, ActiveMaxY: number = 0, Height - 1
	if PrevMinY ~= nil and PrevMaxY ~= nil then
		ActiveMinY, ActiveMaxY = math.max(0, math.min(CurMinY, PrevMinY)), math.min(Height - 1, math.max(CurMaxY, PrevMaxY))
		if ActiveMinY > ActiveMaxY then
			for WorkerIdx = 1, WorkerCount do BandStarts[WorkerIdx], BandEnds[WorkerIdx] = Height, Height - 1 end
			buffer.fill(RowToWorker, 0, 0, Height)
			return CurMinY, CurMaxY
		end
		if TileAlign then
			ActiveMinY = (ActiveMinY // TILE_SIZE) * TILE_SIZE
			ActiveMaxY = math.min(Height - 1, ((ActiveMaxY // TILE_SIZE) + 1) * TILE_SIZE - 1)
		end
	end

	if ActiveMinY > 0 then buffer.fill(RowToWorker, 0, 0, ActiveMinY) end
	if ActiveMaxY < Height - 1 then buffer.fill(RowToWorker, ActiveMaxY + 1, 0, Height - 1 - ActiveMaxY) end

	const ActiveSpan = ActiveMaxY - ActiveMinY + 1 :: number
	if WorkerCount == 1 then
		BandStarts[1], BandEnds[1] = ActiveMinY, ActiveMaxY
		buffer.fill(RowToWorker, ActiveMinY, 1, ActiveSpan)
		return CurMinY, CurMaxY
	end

	if TotalTriWork <= 0 then
		const UniformBandHeight = math.ceil(ActiveSpan / WorkerCount) :: number
		const SnapQuadRows = (ActiveSpan >= WorkerCount * 4) :: boolean
		const SnapOddPairs = (not SnapQuadRows and ActiveSpan >= WorkerCount * 2) :: boolean
		const ReserveStride = (if SnapQuadRows then 4 elseif SnapOddPairs then 2 else 1) :: number
		local CurrentStart = ActiveMinY :: number
		for WorkerIdx = 1, WorkerCount do
			if CurrentStart > ActiveMaxY then BandStarts[WorkerIdx], BandEnds[WorkerIdx] = Height, Height - 1; continue end
			const MaxEndRow = math.max(CurrentStart, ActiveMaxY - (WorkerCount - WorkerIdx) * ReserveStride) :: number
			local EndRow = (if WorkerIdx == WorkerCount then ActiveMaxY else math.min(CurrentStart + UniformBandHeight - 1, MaxEndRow)) :: number
			if SnapQuadRows and WorkerIdx < WorkerCount then
				const QuadEnd = bit32.bor(EndRow, 3) :: number
				const QuadDown = (bit32.band(EndRow, 0xFFFFFFFC) - 1) :: number
				EndRow = if QuadEnd <= MaxEndRow then QuadEnd elseif QuadDown >= CurrentStart then QuadDown else EndRow
			elseif SnapOddPairs and WorkerIdx < WorkerCount then
				const OddEnd = bit32.bor(EndRow, 1) :: number
				EndRow = if OddEnd <= MaxEndRow then OddEnd elseif EndRow > CurrentStart then EndRow - 1 else EndRow
			end
			BandStarts[WorkerIdx], BandEnds[WorkerIdx] = CurrentStart, EndRow
			buffer.fill(RowToWorker, CurrentStart, WorkerIdx, EndRow - CurrentStart + 1)
			CurrentStart = EndRow + 1
		end
		return CurMinY, CurMaxY
	end

	const BaseRowCost = (if EmpiricalInfo == true
		then 1
		else math.max(1, TotalTriWork // (ActiveSpan * EMPTY_ROW_WORK_DIVISOR))) :: number
	local TotalWork = 0 :: number
	for RowY = ActiveMinY, ActiveMaxY do
		const ByteOffset = RowY * 4 :: number
		TotalWork += buffer.readu32(CumulativeWork, ByteOffset) + BaseRowCost
		buffer.writeu32(CumulativeWork, ByteOffset, TotalWork)
	end

	const UseTileAlign = (TileAlign == true and ActiveSpan >= WorkerCount * TILE_SIZE * 2) :: boolean
	const SnapQuadRows = (not UseTileAlign and ActiveSpan >= WorkerCount * 4) :: boolean
	if SnapQuadRows and WorkerWeights == nil and bit32.band(ActiveMinY, 3) == 0 and bit32.band(ActiveSpan, 3) == 0 then
		WorkerQuadPartitionHelper.PartitionQuadsMinMax(
			CumulativeWork, RowToWorker, ActiveMinY, ActiveMaxY,
			bit32.rshift(ActiveSpan, 2), WorkerCount, TotalWork, BandStarts, BandEnds
		)
		return CurMinY, CurMaxY
	end
	const SnapOddPairs = (not UseTileAlign and not SnapQuadRows and ActiveSpan >= WorkerCount * 2) :: boolean
	const ReserveStride = (if SnapQuadRows then 4 elseif SnapOddPairs then 2 else 1) :: number
	local CurrentRow: number, CumulativeShare: number = ActiveMinY, 0
	for WorkerIdx = 1, WorkerCount - 1 do
		if CurrentRow > ActiveMaxY then BandStarts[WorkerIdx], BandEnds[WorkerIdx] = Height, Height - 1; continue end
		const MaxEndRow = math.max(CurrentRow, ActiveMaxY - (WorkerCount - WorkerIdx) * ReserveStride) :: number
		local TargetWork: number
		if WorkerWeights ~= nil then
			CumulativeShare += WorkerWeights[WorkerIdx] or (1 / WorkerCount)
			TargetWork = TotalWork * CumulativeShare
		else
			TargetWork = (TotalWork * WorkerIdx) / WorkerCount
		end

		local SplitRow = CurrentRow :: number
		while SplitRow < MaxEndRow and buffer.readu32(CumulativeWork, SplitRow * 4) < TargetWork do SplitRow += 1 end
		if SplitRow > CurrentRow then
			const PrevCum: number, CurCum: number =
				buffer.readu32(CumulativeWork, (SplitRow - 1) * 4), buffer.readu32(CumulativeWork, SplitRow * 4)
			if (TargetWork - PrevCum) < (CurCum - TargetWork) then SplitRow -= 1 end
		end
		if UseTileAlign then
			const SnappedEnd = math.clamp(((SplitRow + 1 + TILE_SIZE // 2) // TILE_SIZE) * TILE_SIZE - 1, CurrentRow, MaxEndRow) :: number
			if SnappedEnd >= CurrentRow + TILE_SIZE - 1 or SnappedEnd == MaxEndRow then SplitRow = SnappedEnd end
		elseif SnapQuadRows then
			const QuadEnd = bit32.bor(SplitRow, 3) :: number
			const QuadDown = bit32.band(SplitRow, 0xFFFFFFFC) - 1 :: number
			if QuadEnd <= MaxEndRow then
				SplitRow = QuadEnd
			elseif QuadDown >= CurrentRow then
				SplitRow = QuadDown
			end
		elseif SnapOddPairs then
			const OddEnd = bit32.bor(SplitRow, 1) :: number
			if OddEnd <= MaxEndRow then
				SplitRow = OddEnd
			elseif SplitRow > CurrentRow then
				SplitRow -= 1
			end
		end

		BandStarts[WorkerIdx], BandEnds[WorkerIdx] = CurrentRow, SplitRow
		buffer.fill(RowToWorker, CurrentRow, WorkerIdx, SplitRow - CurrentRow + 1)
		CurrentRow = SplitRow + 1
	end

	if CurrentRow <= ActiveMaxY then
		BandStarts[WorkerCount], BandEnds[WorkerCount] = CurrentRow, ActiveMaxY
		buffer.fill(RowToWorker, CurrentRow, WorkerCount, ActiveMaxY - CurrentRow + 1)
	else
		BandStarts[WorkerCount], BandEnds[WorkerCount] = Height, Height - 1
	end
	return CurMinY, CurMaxY
end

RenderingRep.BindPartitionHelper(WorkerPartitionHelper)

return WorkerPartitionHelper
