--!strict
--!native
--!optimize 2

-- Temporary 60-frame live telemetry probe for /optimizeSystem (removed in Step 4).

local WarmupFrames = 90 :: number
local SampleCount = 0 :: number
local TotalSeenFrames = 0 :: number

local SumTotalMs = 0 :: number
local MinTotalMs = math.huge :: number
local MaxTotalMs = 0 :: number
local FrameTotals = table.create(60, 0) :: { number }

local SumGatherMs = 0 :: number
local SumStageMs = 0 :: number
local SumWorkerMaxMs = 0 :: number
local SumUploadMs = 0 :: number
local SumSpriteMs = 0 :: number
local SumTileMs = 0 :: number
local SumUntexTris = 0 :: number
local SumTexTris = 0 :: number
local SumSprites = 0 :: number
local SumCacheHits = 0 :: number
local SumCacheMisses = 0 :: number

local WorkerTimeSums = table.create(16, 0) :: { number }
local WorkerSpriteSums = table.create(16, 0) :: { number }
local WorkerRowSums = table.create(16, 0) :: { number }

local CurFrameSpriteMaxMs = 0 :: number
local CurFrameTileMaxMs = 0 :: number
local CurFrameHits = 0 :: number
local CurFrameMisses = 0 :: number
local CurWorkerSprites = table.create(16, 0) :: { number }

local RenderPerfProbe = {}

function RenderPerfProbe.RecordWorkerDetail(
	WorkerIdx: number?,
	TileSecs: number?,
	SpriteSecs: number?,
	CacheHits: number?,
	CacheMisses: number?
)
	const TMs = (TileSecs or 0) * 1000 :: number
	const SMs = (SpriteSecs or 0) * 1000 :: number
	if TMs > CurFrameTileMaxMs then
		CurFrameTileMaxMs = TMs
	end
	if SMs > CurFrameSpriteMaxMs then
		CurFrameSpriteMaxMs = SMs
	end
	if WorkerIdx and WorkerIdx >= 1 and WorkerIdx <= 16 then
		CurWorkerSprites[WorkerIdx] = SMs
	end
	CurFrameHits += (CacheHits or 0)
	CurFrameMisses += (CacheMisses or 0)
end

function RenderPerfProbe.RecordFrameComplete(Self: any)
	TotalSeenFrames += 1
	if TotalSeenFrames <= WarmupFrames then
		CurFrameSpriteMaxMs, CurFrameTileMaxMs, CurFrameHits, CurFrameMisses = 0, 0, 0, 0
		return
	end

	const GatherMs = (Self.LastGatherCpuTime or 0) * 1000 :: number
	const StageMs = (Self.MaxStageCpuTime or 0) * 1000 :: number
	const WorkerMaxMs = (Self.MaxWorkerCpuTime or 0) * 1000 :: number
	const UploadMs = (Self.UploadCpuTime or 0) * 1000 :: number
	const TotalMs = GatherMs + StageMs + WorkerMaxMs + UploadMs :: number

	SampleCount += 1
	FrameTotals[SampleCount] = TotalMs
	SumTotalMs += TotalMs
	if TotalMs < MinTotalMs then
		MinTotalMs = TotalMs
	end
	if TotalMs > MaxTotalMs then
		MaxTotalMs = TotalMs
	end

	SumGatherMs += GatherMs
	SumStageMs += StageMs
	SumWorkerMaxMs += WorkerMaxMs
	SumUploadMs += UploadMs
	SumSpriteMs += CurFrameSpriteMaxMs
	SumTileMs += CurFrameTileMaxMs
	SumUntexTris += (Self.StageOutput and Self.StageOutput.UntexCount or 0)
	SumTexTris += (Self.StageOutput and Self.StageOutput.TexCount or 0)
	SumSprites += (Self.QuadRenderer and Self.QuadRenderer.LastDrawnCount or 0)
	SumCacheHits += CurFrameHits
	SumCacheMisses += CurFrameMisses

	const WCount = Self.ExpectedWorkers :: number
	const RasterTimes: { number } = Self.WorkerRasterCpuTimes
	const BandStarts: { number } = Self.BandStarts
	const BandEnds: { number } = Self.BandEnds
	for w = 1, WCount do
		WorkerTimeSums[w] = (WorkerTimeSums[w] or 0) + (RasterTimes[w] or 0) * 1000
		WorkerSpriteSums[w] = (WorkerSpriteSums[w] or 0) + (CurWorkerSprites[w] or 0)
		const Rows = math.max(0, (BandEnds[w] or -1) - (BandStarts[w] or 0) + 1) :: number
		WorkerRowSums[w] = (WorkerRowSums[w] or 0) + Rows
		CurWorkerSprites[w] = 0
	end

	CurFrameSpriteMaxMs, CurFrameTileMaxMs, CurFrameHits, CurFrameMisses = 0, 0, 0, 0

	if SampleCount < 60 then
		return
	end

	const Sorted = table.clone(FrameTotals)
	table.sort(Sorted)
	const P95Ms = Sorted[57] :: number
	const InvN = 1 / 60 :: number

	local WSum = 0 :: number
	local WMax = 0 :: number
	local WMin = math.huge :: number
	local WorkerParts = table.create(WCount) :: { string }
	for w = 1, WCount do
		const WAvg = WorkerTimeSums[w] * InvN :: number
		const WSAvg = WorkerSpriteSums[w] * InvN :: number
		const WRows = math.round(WorkerRowSums[w] * InvN) :: number
		WSum += WAvg
		if WAvg > WMax then
			WMax = WAvg
		end
		if WAvg < WMin then
			WMin = WAvg
		end
		WorkerParts[w] = string.format("W%d=%.2f(spr:%.2f,r:%d)", w, WAvg, WSAvg, WRows)
		WorkerTimeSums[w], WorkerSpriteSums[w], WorkerRowSums[w] = 0, 0, 0
	end
	const WMean = if WCount > 0 then WSum / WCount else 0 :: number
	const SkewRatio = if WMean > 1e-6 then WMax / WMean else 1 :: number

	print(string.format(
		"[PERF] Res=%dx%d | Total Avg=%.2fms Min=%.2fms P95=%.2fms Max=%.2fms | Gather=%.2f Stage=%.2f WorkerMax=%.2f(TileMax=%.2f SprMax=%.2f) Upload=%.2f | UT=%d TT=%d Spr=%.1f | TexCache Hit=%.1f Miss=%.1f",
		Self.ActiveFrameWidth or 0,
		Self.ActiveFrameHeight or 0,
		SumTotalMs * InvN,
		MinTotalMs,
		P95Ms,
		MaxTotalMs,
		SumGatherMs * InvN,
		SumStageMs * InvN,
		SumWorkerMaxMs * InvN,
		SumTileMs * InvN,
		SumSpriteMs * InvN,
		SumUploadMs * InvN,
		math.round(SumUntexTris * InvN),
		math.round(SumTexTris * InvN),
		SumSprites * InvN,
		SumCacheHits * InvN,
		SumCacheMisses * InvN
	))
	print(string.format(
		"[PERF-WORKERS] Skew=%.2f (Min=%.2f Avg=%.2f Max=%.2f) | %s",
		SkewRatio,
		WMin,
		WMean,
		WMax,
		table.concat(WorkerParts, " ")
	))

	SampleCount = 0
	SumTotalMs, MinTotalMs, MaxTotalMs = 0, math.huge, 0
	SumGatherMs, SumStageMs, SumWorkerMaxMs, SumUploadMs = 0, 0, 0, 0
	SumSpriteMs, SumTileMs, SumUntexTris, SumTexTris, SumSprites = 0, 0, 0, 0, 0
	SumCacheHits, SumCacheMisses = 0, 0
end

return RenderPerfProbe
