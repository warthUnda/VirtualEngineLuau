--!strict
--!native
--!optimize 2

--[=[
	@class WorkerPartitionHelper
	Scanline difference-array cost tracking, dirty-sky Y-band partitioning,
	adaptive worker weight balancing, and scatter delegation.
]=]

const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

const RenderConfig = require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Configs"):WaitForChild("RenderConfig"))
const WorkerScatterHelper = require(script.Parent:WaitForChild("WorkerScatterHelper"))

const TILE_SIZE = (RenderConfig.RasterTileSize or 32) :: number
const STAGE_WEIGHTED_MIN_ENTITIES = (RenderConfig.StageWeightedMinEntities or 9) :: number
const STAGE_FIRST_WORKER_SHARE = (RenderConfig.StageFirstWorkerShare or 0.30) :: number
const UNTEX_SPAN_WEIGHT = (RenderConfig.UntexturedRowSpanWeight or 1) :: number
const UNTEX_BASE_COST = (RenderConfig.UntexturedRowBaseCost or 22) :: number
const TEX_SPAN_WEIGHT = (RenderConfig.TexturedRowSpanWeight or 2.6) :: number
const TEX_BASE_COST = (RenderConfig.TexturedRowBaseCost or 28) :: number
const EMPTY_ROW_WORK_DIVISOR = (RenderConfig.EmptyRowWorkDivisor or 8) :: number
const ADAPTIVE_BAND_GAIN = (RenderConfig.AdaptiveBandGain or 0.05) :: number
const ADAPTIVE_BAND_ERROR_CLAMP = (RenderConfig.AdaptiveBandErrorClamp or 0.30) :: number
const ADAPTIVE_BAND_MIN_WEIGHT = (RenderConfig.AdaptiveBandMinWeight or 0.05) :: number
const ADAPTIVE_BAND_MAX_WEIGHT = (RenderConfig.AdaptiveBandMaxWeight or 0.40) :: number

export type ScatterRequest = WorkerScatterHelper.ScatterRequest

local WorkerPartitionHelper = {
	ScatterDualChunksToWorkers = WorkerScatterHelper.ScatterDualChunksToWorkers,
	DispatchStagedTriangles = WorkerScatterHelper.DispatchStagedTriangles,
}

function WorkerPartitionHelper.RecordTriangleRowWork(
	RowWorkDiff: buffer,
	MinX: number, MaxX: number,
	MinY: number, MaxY: number,
	TextureId: number
)
	const MaxRow = (buffer.len(RowWorkDiff) // 4) - 2 :: number
	if MaxRow < 0 or MinX > MaxX then return end
	const ClampedMinY, ClampedMaxY = math.max(0, MinY), math.min(MaxRow, MaxY)
	if ClampedMinY > ClampedMaxY then return end
	const HalfSpan = math.max(1, MaxX - MinX + 1) * 0.5 :: number
	const RowCost = if TextureId > 0
		then math.floor(HalfSpan * TEX_SPAN_WEIGHT + TEX_BASE_COST)
		else math.floor(HalfSpan * UNTEX_SPAN_WEIGHT + UNTEX_BASE_COST) :: number
	const StartOffset, EndAfterOffset = ClampedMinY * 4, (ClampedMaxY + 1) * 4
	buffer.writei32(RowWorkDiff, StartOffset, buffer.readi32(RowWorkDiff, StartOffset) + RowCost)
	buffer.writei32(RowWorkDiff, EndAfterOffset, buffer.readi32(RowWorkDiff, EndAfterOffset) - RowCost)
end

function WorkerPartitionHelper.ComputeStageChunkCounts(
	EntityCount: number, WorkerCount: number, OutCounts: { number }
): number
	if EntityCount <= 0 or WorkerCount <= 0 then return 0 end
	if WorkerCount == 3 and EntityCount >= STAGE_WEIGHTED_MIN_ENTITIES then
		const FirstCount = math.max(1, math.floor(EntityCount * STAGE_FIRST_WORKER_SHARE)) :: number
		const Remaining = EntityCount - FirstCount :: number
		const SecondCount = math.ceil(Remaining * 0.5) :: number
		OutCounts[1], OutCounts[2], OutCounts[3] = FirstCount, SecondCount, Remaining - SecondCount
		return 3
	end
	const BaseSize = math.ceil(EntityCount / WorkerCount) :: number
	local Dispatched, Assigned = 0, 0
	for _ = 1, WorkerCount do
		if Assigned >= EntityCount then break end
		const Count = math.min(BaseSize, EntityCount - Assigned) :: number
		Dispatched += 1
		OutCounts[Dispatched] = Count
		Assigned += Count
	end
	return Dispatched
end

function WorkerPartitionHelper.UpdateAdaptiveBandWeights(
	Weights: { number }, WorkerCpuTimes: { number }, WorkerCount: number
)
	if WorkerCount <= 1 then return end
	local TotalTime = 0 :: number
	for w = 1, WorkerCount do TotalTime += WorkerCpuTimes[w] or 0 end
	const MeanTime = TotalTime / WorkerCount :: number
	if MeanTime <= 1e-6 then return end
	const InvMean = 1 / MeanTime :: number
	local WeightSum = 0 :: number
	for w = 1, WorkerCount do
		const CpuTime = WorkerCpuTimes[w] or MeanTime :: number
		const RatioErr = math.clamp((MeanTime - CpuTime) * InvMean, -ADAPTIVE_BAND_ERROR_CLAMP, ADAPTIVE_BAND_ERROR_CLAMP) :: number
		const NextWeight = math.clamp((Weights[w] or (1 / WorkerCount)) * (1 + ADAPTIVE_BAND_GAIN * RatioErr), ADAPTIVE_BAND_MIN_WEIGHT, ADAPTIVE_BAND_MAX_WEIGHT) :: number
		Weights[w] = NextWeight
		WeightSum += NextWeight
	end
	const InvWeightSum = 1 / WeightSum :: number
	for w = 1, WorkerCount do Weights[w] *= InvWeightSum end
end

function WorkerPartitionHelper.PartitionWorkerBands(
	RowWorkDiff: buffer, CumulativeWork: buffer, RowToWorker: buffer,
	Height: number, WorkerCount: number,
	BandStarts: { number }, BandEnds: { number },
	WorkerWeights: { number }?, PrevMinY: number?, PrevMaxY: number?, TileAlign: boolean?
): (number, number)
	if Height <= 0 or WorkerCount <= 0 then return Height, -1 end

	local RunningRowWork, TotalTriWork = 0, 0
	local CurMinY, CurMaxY = Height, -1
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

	local ActiveMinY, ActiveMaxY = 0, Height - 1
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
		local CurrentStart = ActiveMinY :: number
		for WorkerIdx = 1, WorkerCount do
			if CurrentStart > ActiveMaxY then BandStarts[WorkerIdx], BandEnds[WorkerIdx] = Height, Height - 1; continue end
			const EndRow = if WorkerIdx == WorkerCount then ActiveMaxY else math.min(CurrentStart + UniformBandHeight - 1, math.max(CurrentStart, ActiveMaxY - (WorkerCount - WorkerIdx))) :: number
			BandStarts[WorkerIdx], BandEnds[WorkerIdx] = CurrentStart, EndRow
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
	local CurrentRow, CumulativeShare = ActiveMinY, 0
	for WorkerIdx = 1, WorkerCount - 1 do
		if CurrentRow > ActiveMaxY then BandStarts[WorkerIdx], BandEnds[WorkerIdx] = Height, Height - 1; continue end
		const MaxEndRow = math.max(CurrentRow, ActiveMaxY - (WorkerCount - WorkerIdx)) :: number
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
			const PrevCum, CurCum = buffer.readu32(CumulativeWork, (SplitRow - 1) * 4), buffer.readu32(CumulativeWork, SplitRow * 4)
			if (TargetWork - PrevCum) < (CurCum - TargetWork) then SplitRow -= 1 end
		end
		if UseTileAlign then
			const SnappedEnd = math.clamp(((SplitRow + 1 + TILE_SIZE // 2) // TILE_SIZE) * TILE_SIZE - 1, CurrentRow, MaxEndRow) :: number
			if SnappedEnd >= CurrentRow + TILE_SIZE - 1 or SnappedEnd == MaxEndRow then SplitRow = SnappedEnd end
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

return WorkerPartitionHelper
