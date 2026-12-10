--!strict
--!optimize 2

--[=[
	@class RasterInfoBuffer
	Stores previous-frame per-row rasterization workload telemetry inside `Rasterizer`
	so pre-parallel item organization can partition Y-bands from older frame data without
	any post-stage serial synchronization.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const RenderRoot = script.Parent.Parent

-- Libraries --
const RenderConfig = require(SharedFolder:WaitForChild("Configs"):WaitForChild("RenderConfig"))
const QuadRendererHelper = require(RenderRoot:WaitForChild("QuadRenderer"):WaitForChild("QuadRendererHelper"))

-- Configs --
const DEFAULT_HEIGHT = RenderConfig.RenderHeight :: number
const SPRITE_STRIDE = QuadRendererHelper.SpriteStride :: number
const UNTEX_SPAN_WEIGHT = RenderConfig.UntexturedRowSpanWeight :: number
const UNTEX_BASE_COST = RenderConfig.UntexturedRowBaseCost :: number
const TEX_SPAN_WEIGHT = RenderConfig.TexturedRowSpanWeight :: number
const TEX_BASE_COST = RenderConfig.TexturedRowBaseCost :: number

export type InfoBuffer = {
	Height: number,
	Capacity: number,
	RowWork: buffer,
	HasHistory: boolean,
	FrameId: number,
}

-- Tables --
local RasterInfoBuffer = {}

-- Functions --
-- ============================================================================
-- 1. LIFECYCLE & RESET
-- ============================================================================

--[=[
	Creates an isolated `InfoBuffer` storing `u32` per-scanline raster work costs.
	@param MaxHeight number? -- Initial scanline capacity (defaults to `RenderConfig.RenderHeight`).
	@return InfoBuffer -- Newly allocated raster info buffer state.
]=]
function RasterInfoBuffer.Create(MaxHeight: number?): InfoBuffer
	const Cap = math.max(1, MaxHeight or DEFAULT_HEIGHT) :: number
	return {
		Height = Cap,
		Capacity = Cap,
		RowWork = buffer.create(Cap * 4),
		HasHistory = false,
		FrameId = 0,
	}
end

--[=[
	Clears historical per-row work costs and updates the active frame height.
	@param Info InfoBuffer -- Target raster info buffer state.
	@param ActiveHeight number -- Active logical frame height in scanlines.
]=]
function RasterInfoBuffer.Reset(Info: InfoBuffer, ActiveHeight: number)
	if ActiveHeight > Info.Capacity then
		Info.Capacity = ActiveHeight
		Info.RowWork = buffer.create(ActiveHeight * 4)
	end
	Info.Height = ActiveHeight
	Info.HasHistory = false
	if ActiveHeight > 0 then
		buffer.fill(Info.RowWork, 0, 0, ActiveHeight * 4)
	end
end

-- ============================================================================
-- 2. BAND PRODUCER & MERGE HELPERS
-- ============================================================================

--[=[
	Converts a band-local `(BandHeight + 1) * 4` difference buffer into `BandHeight * 4` `u32` row costs.
	@param DiffBuf buffer -- Band-local `i32` difference buffer.
	@param OutBandInfo buffer -- Output `u32` per-row cost buffer for `[0 .. BandHeight - 1]`.
	@param BandHeight number -- Number of scanlines in the worker band.
]=]
function RasterInfoBuffer.FinalizeBandDiff(DiffBuf: buffer, OutBandInfo: buffer, BandHeight: number)
	local Running = 0 :: number
	for LocalRow = 0, BandHeight - 1 do
		const Off = LocalRow * 4 :: number
		Running += buffer.readi32(DiffBuf, Off)
		buffer.writeu32(OutBandInfo, Off, if Running > 0 then Running else 0)
	end
end

--[=[
	Adds sprite scanline raster work clamped to `[BandStartY, BandEndY]` into `BandInfo`.
	@param BandInfo buffer -- Worker band `u32` per-row workload buffer.
	@param BandStartY number -- Inclusive band start scanline.
	@param BandEndY number -- Inclusive band end scanline.
	@param SpriteBuf buffer -- Packed billboard sprite slice.
	@param SpriteCount number -- Number of staged sprites in `SpriteBuf`.
]=]
function RasterInfoBuffer.AddSpriteBandWork(
	BandInfo: buffer,
	BandStartY: number,
	BandEndY: number,
	SpriteBuf: buffer,
	SpriteCount: number
)
	if SpriteCount <= 0 or BandStartY > BandEndY then
		return
	end
	const MaxBytes = buffer.len(SpriteBuf) :: number
	const BandHeight = BandEndY - BandStartY + 1 :: number
	if buffer.len(BandInfo) < BandHeight * 4 then
		return
	end
	for i = 0, SpriteCount - 1 do
		const Off = i * SPRITE_STRIDE :: number
		if Off + SPRITE_STRIDE > MaxBytes then
			break
		end
		const MinX = buffer.readi16(SpriteBuf, Off + 4) :: number
		const MaxX = buffer.readi16(SpriteBuf, Off + 6) :: number
		const MinY = math.max(BandStartY, buffer.readi16(SpriteBuf, Off + 8)) :: number
		const MaxY = math.min(BandEndY, buffer.readi16(SpriteBuf, Off + 10)) :: number
		const FirstOddY = bit32.bor(if MinY > 0 then MinY else 0, 1) :: number
		if MinX > MaxX or FirstOddY > MaxY then
			continue
		end
		const HalfSpan = math.max(1, MaxX - MinX + 1) * 0.5 :: number
		const TexId = buffer.readu16(SpriteBuf, Off + 28) :: number
		const Cost = if TexId > 0
			then math.floor(HalfSpan * TEX_SPAN_WEIGHT + TEX_BASE_COST)
			else math.floor(HalfSpan * UNTEX_SPAN_WEIGHT + UNTEX_BASE_COST) :: number
		for RowY = FirstOddY, MaxY, 2 do
			const RowOff = (RowY - BandStartY) * 4 :: number
			buffer.writeu32(BandInfo, RowOff, buffer.readu32(BandInfo, RowOff) + Cost)
		end
	end
end

--[=[
	Copies a completed worker band's `BandInfoSlice` into `[BandStartY .. BandEndY]` of `Info.RowWork`.
	@param Info InfoBuffer -- Target raster info buffer state.
	@param BandStartY number -- Inclusive band start scanline.
	@param BandEndY number -- Inclusive band end scanline.
	@param BandInfoSlice buffer -- Disjoint `BandHeight * 4` `u32` per-row cost slice.
	@param FrameId number? -- Optional monotonic frame identifier.
]=]
function RasterInfoBuffer.ApplyBandSlice(
	Info: InfoBuffer,
	BandStartY: number,
	BandEndY: number,
	BandInfoSlice: buffer,
	FrameId: number?
)
	if BandStartY < 0 or BandStartY > BandEndY then
		return
	end
	if BandEndY >= Info.Capacity then
		return
	end
	const BandBytes = (BandEndY - BandStartY + 1) * 4 :: number
	if buffer.len(BandInfoSlice) < BandBytes then
		return
	end
	if Info.HasHistory then
		const Dst = Info.RowWork
		const BaseOff = BandStartY * 4 :: number
		for Off = 0, BandBytes - 4, 4 do
			const DstOff = BaseOff + Off :: number
			const OldVal = buffer.readu32(Dst, DstOff) :: number
			const NewVal = buffer.readu32(BandInfoSlice, Off) :: number
			buffer.writeu32(Dst, DstOff, if OldVal > 0 then (NewVal * 3 + OldVal + 2) // 4 else NewVal)
		end
	else
		buffer.copy(Info.RowWork, BandStartY * 4, BandInfoSlice, 0, BandBytes)
	end
	Info.HasHistory = true
	if FrameId ~= nil then
		Info.FrameId = FrameId
	end
end

-- ============================================================================
-- 3. CONSUMER ACCESSORS (PRE-PARALLEL PARTITIONING)
-- ============================================================================

--[=[
	Encodes older-frame `Info.RowWork` into a difference array `OutRowWorkDiff` (`(ActiveHeight + 1) * 4` bytes)
	for `WorkerPartitionHelper.PartitionWorkerBands`.
	@param Info InfoBuffer -- Source raster info buffer containing older frame data.
	@param OutRowWorkDiff buffer -- Output difference array buffer.
	@param ActiveHeight number -- Active logical frame height in scanlines.
	@return boolean -- True when historical row data was present and copied.
]=]
function RasterInfoBuffer.WriteRowWorkDiff(
	Info: InfoBuffer,
	OutRowWorkDiff: buffer,
	ActiveHeight: number
): boolean
	if ActiveHeight <= 0 then
		return false
	end
	if not Info.HasHistory or Info.Height ~= ActiveHeight then
		buffer.fill(OutRowWorkDiff, 0, 0, (ActiveHeight + 1) * 4)
		return false
	end
	const Src = Info.RowWork
	local Prev = 0 :: number
	for RowY = 0, ActiveHeight - 1 do
		const Off = RowY * 4 :: number
		const Cur = buffer.readu32(Src, Off) :: number
		buffer.writei32(OutRowWorkDiff, Off, Cur - Prev)
		Prev = Cur
	end
	buffer.writei32(OutRowWorkDiff, ActiveHeight * 4, -Prev)
	return true
end

--[=[
	Returns the raw `u32` per-scanline workload buffer owned by `Info`.
	@param Info InfoBuffer -- Source raster info buffer state.
	@return buffer -- Contiguous `u32` scanline workload buffer.
]=]
function RasterInfoBuffer.GetRowWorkBuffer(Info: InfoBuffer): buffer
	return Info.RowWork
end

--[=[
	Calibrates `BandInfo` rows in `[LocalStartY .. LocalStartY + StripHeight - 1]` using empirical
	tile-strip rasterization CPU seconds, distributing `0.1 us` ticks across `4px` even sub-bands
	proportional to their binned row work while preserving a positive floor on empty sub-bands.
	@param BandInfo buffer -- Worker band `u32` per-row workload buffer.
	@param LocalStartY number -- 0-based start row offset inside `BandInfo`.
	@param StripHeight number -- Number of scanlines in the calibrated strip.
	@param StripSeconds number -- Measured CPU duration in seconds (`os.clock()` delta).
]=]
function RasterInfoBuffer.CalibrateStripTiming(
	BandInfo: buffer,
	LocalStartY: number,
	StripHeight: number,
	StripSeconds: number
)
	if StripHeight <= 0 then
		return
	end
	const MaxRows = (buffer.len(BandInfo) // 4) :: number
	const StartRow = math.max(0, LocalStartY) :: number
	const EndRow = math.min(MaxRows - 1, LocalStartY + StripHeight - 1) :: number
	if StartRow > EndRow then
		return
	end

	const SpanRows = (EndRow - StartRow + 1) :: number
	const TotalTicks = math.max(SpanRows, math.floor(math.max(0, StripSeconds) * 1e7 + 0.5)) :: number
	local TotalDensity = 0 :: number
	for Row = StartRow, EndRow do
		TotalDensity += buffer.readu32(BandInfo, Row * 4)
	end

	if TotalDensity <= 0 then
		const UniformTick = math.max(1, (TotalTicks + SpanRows // 2) // SpanRows) :: number
		for Row = StartRow, EndRow do
			buffer.writeu32(BandInfo, Row * 4, UniformTick)
		end
		return
	end

	const Distributable = math.max(0, TotalTicks - SpanRows) :: number
	local QuadStart = StartRow :: number
	while QuadStart <= EndRow do
		const QuadEnd = math.min(EndRow, QuadStart + 3 - bit32.band(QuadStart, 3)) :: number
		const QuadRows = (QuadEnd - QuadStart + 1) :: number
		local QuadDensity = 0 :: number
		for Row = QuadStart, QuadEnd do
			QuadDensity += buffer.readu32(BandInfo, Row * 4)
		end
		const QuadTicks = QuadRows + math.floor(Distributable * (QuadDensity / TotalDensity) + 0.5) :: number
		const RowTicks = math.max(1, (QuadTicks + QuadRows // 2) // QuadRows) :: number
		for Row = QuadStart, QuadEnd do
			buffer.writeu32(BandInfo, Row * 4, RowTicks)
		end
		QuadStart = QuadEnd + 1
	end
end

--[=[
	Folds a worker's measured geometry-staging CPU seconds (`StageSeconds`) into `BandInfo`'s
	`4px` even sub-bands so band partitioning balances joint `(Stage + Raster)` cost.
	@param BandInfo buffer -- Worker band `u32` per-row workload buffer.
	@param BandHeight number -- Active logical height of the worker band.
	@param StageSeconds number -- Measured `Worker_StageEntities` CPU seconds.
]=]
function RasterInfoBuffer.AddStageBandTiming(BandInfo: buffer, BandHeight: number, StageSeconds: number)
	if BandHeight <= 0 or StageSeconds <= 0 then
		return
	end
	const ClampedRows = math.min(BandHeight, buffer.len(BandInfo) // 4) :: number
	if ClampedRows <= 0 then
		return
	end
	const RawStageTicks = math.floor(StageSeconds * 1e7 + 0.5) :: number
	if RawStageTicks <= 0 then
		return
	end
	const EffectiveRows = math.max(ClampedRows, 32) :: number
	const StageTicks = math.max(1, math.floor(RawStageTicks * (ClampedRows / EffectiveRows) + 0.5)) :: number

	local TotalCur = 0 :: number
	for Row = 0, ClampedRows - 1 do
		TotalCur += buffer.readu32(BandInfo, Row * 4)
	end
	if TotalCur <= 0 then
		const AddUniform = math.max(1, (StageTicks + ClampedRows // 2) // ClampedRows) :: number
		for Row = 0, ClampedRows - 1 do
			buffer.writeu32(BandInfo, Row * 4, AddUniform)
		end
		return
	end

	const UniformShareTicks = (StageTicks // 4) :: number
	const DensityShareTicks = (StageTicks - UniformShareTicks) :: number
	const BasePerRow = (UniformShareTicks // ClampedRows) :: number
	local QuadStart = 0 :: number
	while QuadStart < ClampedRows do
		const QuadEnd = math.min(ClampedRows - 1, QuadStart + 3) :: number
		const QuadRows = (QuadEnd - QuadStart + 1) :: number
		local QuadCur = 0 :: number
		for Row = QuadStart, QuadEnd do
			QuadCur += buffer.readu32(BandInfo, Row * 4)
		end
		const AddPerRow = (BasePerRow + math.floor((DensityShareTicks * (QuadCur / TotalCur)) / QuadRows + 0.5)) :: number
		if AddPerRow > 0 then
			for Row = QuadStart, QuadEnd do
				const Off = Row * 4 :: number
				buffer.writeu32(BandInfo, Off, buffer.readu32(BandInfo, Off) + AddPerRow)
			end
		end
		QuadStart = QuadEnd + 1
	end
end

--[=[
	Sums stored empirical scanline workload across `[StartY .. EndY]` inside `Info`.
	@param Info InfoBuffer -- Source raster info buffer state.
	@param StartY number -- Inclusive start scanline.
	@param EndY number -- Inclusive end scanline.
	@return number -- Total accumulated row workload in `[StartY .. EndY]`.
]=]
function RasterInfoBuffer.SumBandWork(Info: InfoBuffer, StartY: number, EndY: number): number
	if not Info.HasHistory or StartY > EndY or Info.Height <= 0 then
		return 0
	end
	const ClampedStart = math.max(0, StartY) :: number
	const ClampedEnd = math.min(Info.Height - 1, EndY) :: number
	const Src = Info.RowWork
	local Sum = 0 :: number
	for Row = ClampedStart, ClampedEnd do
		Sum += buffer.readu32(Src, Row * 4)
	end
	return Sum
end

--[=[
	Reads the stored workload value for scanline `RowY` (`0`-based).
	@param Info InfoBuffer -- Source raster info buffer state.
	@param RowY number -- 0-based scanline index.
	@return number -- Stored workload cost (`0` if out of range).
]=]
function RasterInfoBuffer.GetRowWork(Info: InfoBuffer, RowY: number): number
	if RowY < 0 or RowY >= Info.Height then
		return 0
	end
	return buffer.readu32(Info.RowWork, RowY * 4)
end

return RasterInfoBuffer
