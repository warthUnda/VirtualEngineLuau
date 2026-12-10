--!strict
--!optimize 2

--[=[
	@class WorkerQuadPartitionHelper
	Min-max optimal 1D contiguous `4px` sub-band partitioning for `WorkerPartitionHelper`.
	Finds the globally minimal bottleneck worker cost via binary search and equalizes
	non-bottleneck bands across remaining `4`-row quads with zero heap allocations.
]=]

-- Tables --
local WorkerQuadPartitionHelper = {}

-- Local Functions --
local function CanFitQuadSuffix(
	CumulativeWork: buffer,
	ActiveMinY: number,
	StartQuad: number,
	NumQuads: number,
	WorkersLeft: number,
	PrevCum: number,
	TotalWork: number,
	Limit: number
): boolean
	local CurPrev = PrevCum :: number
	local NextQ = StartQuad :: number
	for Rem = WorkersLeft - 1, 1, -1 do
		const MaxQ = (NumQuads - Rem) :: number
		local PickQ = NextQ :: number
		if (buffer.readu32(CumulativeWork, (ActiveMinY + PickQ * 4 - 1) * 4) - CurPrev) > Limit then
			return false
		end
		while
			PickQ < MaxQ
			and (buffer.readu32(CumulativeWork, (ActiveMinY + (PickQ + 1) * 4 - 1) * 4) - CurPrev) <= Limit
		do
			PickQ += 1
		end
		CurPrev = buffer.readu32(CumulativeWork, (ActiveMinY + PickQ * 4 - 1) * 4)
		NextQ = PickQ + 1
	end
	return (TotalWork - CurPrev) <= Limit
end

-- Functions --
-- ============================================================================
-- 1. MIN-MAX OPTIMAL 4-ROW SUB-BAND PARTITIONING
-- ============================================================================

--[=[
	Partitions `NumQuads` (`4`-row aligned `[ActiveMinY .. ActiveMaxY]`) across `WorkerCount`
	contiguous worker bands so `max_w(BandCost_w)` is globally minimized and slack bands stay balanced.
	@param CumulativeWork buffer -- `u32` prefix-sum scanline work buffer.
	@param RowToWorker buffer -- Output `u8` scanline-to-worker lookup table.
	@param ActiveMinY number -- `4`-row-aligned inclusive active min scanline.
	@param ActiveMaxY number -- `4k - 1` inclusive active max scanline.
	@param NumQuads number -- Number of `4`-row sub-bands (`(ActiveMaxY - ActiveMinY + 1) // 4`).
	@param WorkerCount number -- Active parallel worker Actor count.
	@param TotalWork number -- Total prefix work at `ActiveMaxY`.
	@param BandStarts { number } -- Output inclusive band start rows (`1 .. WorkerCount`).
	@param BandEnds { number } -- Output inclusive band end rows (`1 .. WorkerCount`).
]=]
function WorkerQuadPartitionHelper.PartitionQuadsMinMax(
	CumulativeWork: buffer,
	RowToWorker: buffer,
	ActiveMinY: number,
	ActiveMaxY: number,
	NumQuads: number,
	WorkerCount: number,
	TotalWork: number,
	BandStarts: { number },
	BandEnds: { number }
)
	local MaxQuadCost: number, Prev = 0, 0
	for QuadIdx = 1, NumQuads do
		const Cur = buffer.readu32(CumulativeWork, (ActiveMinY + QuadIdx * 4 - 1) * 4) :: number
		const Diff = (Cur - Prev) :: number
		if Diff > MaxQuadCost then
			MaxQuadCost = Diff
		end
		Prev = Cur
	end

	local Lo = math.max(MaxQuadCost, math.ceil(TotalWork / WorkerCount)) :: number
	local Hi = TotalWork :: number
	while Lo < Hi do
		const Mid = ((Lo + Hi) // 2) :: number
		if CanFitQuadSuffix(CumulativeWork, ActiveMinY, 1, NumQuads, WorkerCount, 0, TotalWork, Mid) then
			Hi = Mid
		else
			Lo = Mid + 1
		end
	end
	const BestLimit = Lo :: number

	local StartQ: number, PrevCum: number = 1, 0
	for WorkerIdx = 1, WorkerCount - 1 do
		const RemAfter = (WorkerCount - WorkerIdx) :: number
		const MaxQ = (NumQuads - RemAfter) :: number
		const IdealTarget = (PrevCum + (TotalWork - PrevCum) / (RemAfter + 1)) :: number
		local PickQ = StartQ :: number
		while PickQ < MaxQ and buffer.readu32(CumulativeWork, (ActiveMinY + PickQ * 4 - 1) * 4) < IdealTarget do
			if (buffer.readu32(CumulativeWork, (ActiveMinY + (PickQ + 1) * 4 - 1) * 4) - PrevCum) > BestLimit then
				break
			end
			PickQ += 1
		end
		if PickQ > StartQ then
			const PrevCand = buffer.readu32(CumulativeWork, (ActiveMinY + (PickQ - 1) * 4 - 1) * 4) :: number
			const CurCand = buffer.readu32(CumulativeWork, (ActiveMinY + PickQ * 4 - 1) * 4) :: number
			if (IdealTarget - PrevCand) < (CurCand - IdealTarget) then
				PickQ -= 1
			end
		end
		while
			PickQ < MaxQ
			and not CanFitQuadSuffix(
				CumulativeWork,
				ActiveMinY,
				PickQ + 1,
				NumQuads,
				RemAfter,
				buffer.readu32(CumulativeWork, (ActiveMinY + PickQ * 4 - 1) * 4),
				TotalWork,
				BestLimit
			)
		do
			PickQ += 1
		end
		const StartRow = (ActiveMinY + (StartQ - 1) * 4) :: number
		const EndRow = (ActiveMinY + PickQ * 4 - 1) :: number
		BandStarts[WorkerIdx], BandEnds[WorkerIdx] = StartRow, EndRow
		buffer.fill(RowToWorker, StartRow, WorkerIdx, EndRow - StartRow + 1)
		PrevCum = buffer.readu32(CumulativeWork, EndRow * 4)
		StartQ = PickQ + 1
	end

	const FinalStart = (ActiveMinY + (StartQ - 1) * 4) :: number
	BandStarts[WorkerCount], BandEnds[WorkerCount] = FinalStart, ActiveMaxY
	buffer.fill(RowToWorker, FinalStart, WorkerCount, ActiveMaxY - FinalStart + 1)
end

return WorkerQuadPartitionHelper
