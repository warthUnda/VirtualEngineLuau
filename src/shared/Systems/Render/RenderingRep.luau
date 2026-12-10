--!strict
--!native
--!optimize 2

--[=[
	@class RenderingRep
	Controller representative mapping `Renderer` quality score `1..100` onto
	aspect-preserving resolution scale for `VirtualEngine`'s software rasterizer.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const SystemsFolder = SharedFolder:WaitForChild("Systems")
const ControllerTheoryRoot = SystemsFolder:WaitForChild("ControllerTheory")

-- Libraries --
const ControllerTheoryConfig =
	require(SharedFolder:WaitForChild("Configs"):WaitForChild("ControllerTheoryConfig"))
const RenderConfig = require(SharedFolder:WaitForChild("Configs"):WaitForChild("RenderConfig"))
const ControllerTheoryMath = require(ControllerTheoryRoot:WaitForChild("Core"):WaitForChild("ControllerTheoryMath"))
const ResourceController = require(ControllerTheoryRoot:WaitForChild("Controller"):WaitForChild("ResourceController"))

-- Configs --
const CHANNEL_NAME = "Renderer" :: string
const MIN_SCORE = ControllerTheoryConfig.ControllerMinScore :: number
const MAX_SCORE = ControllerTheoryConfig.ControllerMaxScore :: number
const MIN_RES_SCALE = ControllerTheoryConfig.ControllerMinResolutionScale :: number
const MIN_AREA_FRACTION = MIN_RES_SCALE * MIN_RES_SCALE :: number
const RES_STEP = math.max(1, ControllerTheoryConfig.ControllerResolutionStep :: number) :: number
const MIN_VIEWPORT_DIM = ControllerTheoryConfig.ControllerMinViewportDim :: number
const MIN_WORKER_ENTITIES = ControllerTheoryConfig.ControllerMinWorkerEntities :: number
const MAX_WORKER_ENTITIES = ControllerTheoryConfig.ControllerMaxWorkerEntities :: number
const MIN_SUB_PIXEL_CULL = ControllerTheoryConfig.ControllerMinSubPixelCull :: number
const MAX_SUB_PIXEL_CULL = ControllerTheoryConfig.ControllerMaxSubPixelCull :: number
const MIN_STAGE_FAR_CLIP = ControllerTheoryConfig.ControllerMinStageFarClip :: number
const FULL_STAGE_FAR_CLIP = RenderConfig.RenderFarClip :: number

-- Variables --
local LastFrameElapsedSeconds = 0 :: number
local WorkerEntitiesEnabled = ControllerTheoryConfig.ControllerWorkerEntitiesEnabled ~= false :: boolean
local BoundPartitionHelper: any = nil

-- Tables --
local RenderingRep = {}

-- Functions --
-- ============================================================================
-- 1. QUALITY CURVE & RESOLUTION SCALING
-- ============================================================================

--[=[
	Maps a `1..100` renderer quality score onto area-proportional load fraction `[MIN_AREA_FRACTION, 1]`.
	@param RawScore number -- Renderer score in `1..100`.
	@return number -- Area load fraction.
]=]
function RenderingRep.GetLoadFraction(RawScore: number): number
	const Clamped = math.clamp(RawScore, MIN_SCORE, MAX_SCORE) :: number
	const Unit = (Clamped - MIN_SCORE) / (MAX_SCORE - MIN_SCORE) :: number
	return MIN_AREA_FRACTION + (1 - MIN_AREA_FRACTION) * Unit
end

--[=[
	Inverts an area load fraction `[MIN_AREA_FRACTION, 1]` back into a `1..100` renderer score.
	@param LoadFraction number -- Area load fraction.
	@return number -- Equivalent renderer score.
]=]
function RenderingRep.ScoreFromLoadFraction(LoadFraction: number): number
	const ClampedArea = math.clamp(LoadFraction, MIN_AREA_FRACTION, 1.0) :: number
	const Unit = (ClampedArea - MIN_AREA_FRACTION) / (1 - MIN_AREA_FRACTION) :: number
	return MIN_SCORE + (MAX_SCORE - MIN_SCORE) * Unit
end

--[=[
	Returns the current `Renderer` quality score (`1..100`) from `ResourceController`.
	@return number -- Current renderer quality score.
]=]
function RenderingRep.GetScore(): number
	return ResourceController.GetChannelScore(CHANNEL_NAME)
end

--[=[
	Returns the normalized budget weight assigned to the `Renderer` channel.
	@return number -- Normalized renderer channel weight.
]=]
function RenderingRep.GetWeight(): number
	return ResourceController.State.Weights.Renderer
end

--[=[
	Converts a renderer quality score (or active score) into an aspect-preserving linear resolution scale.
	@param ScoreOverride number? -- Optional score override in `1..100`.
	@return number -- Linear scale factor in `[MIN_RES_SCALE, 1]`.
]=]
function RenderingRep.GetResolutionScale(ScoreOverride: number?): number
	const TargetScore = if ScoreOverride ~= nil then ScoreOverride else RenderingRep.GetScore() :: number
	const ClampedScore = ControllerTheoryMath.ClampScore(TargetScore) :: number
	if ClampedScore >= MAX_SCORE then
		return 1.0
	end
	const Unit = (ClampedScore - MIN_SCORE) / (MAX_SCORE - MIN_SCORE) :: number
	const AreaFraction = MIN_AREA_FRACTION + (1 - MIN_AREA_FRACTION) * Unit :: number
	return math.sqrt(AreaFraction)
end

--[=[
	Reports measured renderer CPU duration for the current frame to `ResourceController`.
	@param ElapsedSeconds number -- Measured renderer frame time in seconds.
]=]
function RenderingRep.ReportFeedback(ElapsedSeconds: number)
	LastFrameElapsedSeconds = math.max(0, ElapsedSeconds)
	ResourceController.ReportChannelFeedback(CHANNEL_NAME, LastFrameElapsedSeconds)
end

--[=[
	Returns the most recently reported renderer frame duration in seconds.
	@return number -- Last reported renderer elapsed time in seconds.
]=]
function RenderingRep.GetLastFrameElapsed(): number
	return LastFrameElapsedSeconds
end

--[=[
	Translates a `1..100` score into quantized `(ScaledWidth, ScaledHeight, LinearScale)`
	preserving aspect ratio and enforcing `ControllerMinViewportDim`.
	@param BaseWidth number -- Base viewport width in pixels.
	@param BaseHeight number -- Base viewport height in pixels.
	@param ScoreOverride number? -- Optional score override in `1..100`.
	@return (number, number, number) -- `(ScaledWidth, ScaledHeight, LinearScale)`.
]=]
function RenderingRep.Interpret(BaseWidth: number, BaseHeight: number, ScoreOverride: number?): (number, number, number)
	const LinearScale = RenderingRep.GetResolutionScale(ScoreOverride) :: number
	if LinearScale >= 1.0 then
		return BaseWidth, BaseHeight, 1.0
	end

	const FloorWidth = math.min(BaseWidth, MIN_VIEWPORT_DIM) :: number
	const FloorHeight = math.min(BaseHeight, MIN_VIEWPORT_DIM) :: number
	const QuantizedWidth = math.floor((BaseWidth * LinearScale) / RES_STEP + 0.5) * RES_STEP :: number
	const QuantizedHeight = math.floor((BaseHeight * LinearScale) / RES_STEP + 0.5) * RES_STEP :: number

	const ScaledWidth = math.clamp(QuantizedWidth, FloorWidth, BaseWidth) :: number
	const ScaledHeight = math.clamp(QuantizedHeight, FloorHeight, BaseHeight) :: number
	return ScaledWidth, ScaledHeight, LinearScale
end

-- ============================================================================
-- 2. WORKER ENTITY BUDGETS & PARALLEL BALANCE
-- ============================================================================

--[=[
	Returns whether adaptive worker-entity projection/chunking budgeting is enabled.
	@return boolean -- True when enabled.
]=]
function RenderingRep.IsWorkerEntitiesEnabled(): boolean
	return WorkerEntitiesEnabled
end

--[=[
	Toggles adaptive worker-entity projection/chunking budgeting (`MaxEntitiesPerWorker`,
	`SubPixelCull`, and `StageFarClip`).
	@param Enabled boolean -- Desired enabled state.
]=]
function RenderingRep.SetWorkerEntitiesEnabled(Enabled: boolean)
	WorkerEntitiesEnabled = Enabled == true
end

--[=[
	Maps renderer quality score `1..100` to worker-entity chunking & projection budgets
	`(MaxEntitiesPerWorker, SubPixelCullPixels, StageFarClip)`. Returns `(0, MinSubPixel, FullFarClip)`
	when disabled or at maximum score (`0` = unlimited entities per worker).
	@param ScoreOverride number? -- Optional score override in `1..100`.
	@return (number, number, number) -- `(MaxEntitiesPerWorker, SubPixelCullPixels, StageFarClip)`.
]=]
function RenderingRep.InterpretWorkerEntities(ScoreOverride: number?): (number, number, number)
	if not WorkerEntitiesEnabled then
		return 0, MIN_SUB_PIXEL_CULL, FULL_STAGE_FAR_CLIP
	end
	const TargetScore = if ScoreOverride ~= nil then ScoreOverride else RenderingRep.GetScore() :: number
	const ClampedScore = ControllerTheoryMath.ClampScore(TargetScore) :: number
	if ClampedScore >= MAX_SCORE then
		return 0, MIN_SUB_PIXEL_CULL, FULL_STAGE_FAR_CLIP
	end
	const Unit = (ClampedScore - MIN_SCORE) / (MAX_SCORE - MIN_SCORE) :: number
	const MaxPerWorker = math.clamp(
		math.floor(MIN_WORKER_ENTITIES + (MAX_WORKER_ENTITIES - MIN_WORKER_ENTITIES) * Unit + 0.5),
		MIN_WORKER_ENTITIES,
		MAX_WORKER_ENTITIES
	) :: number
	const SubPixelCull = MAX_SUB_PIXEL_CULL - (MAX_SUB_PIXEL_CULL - MIN_SUB_PIXEL_CULL) * Unit :: number
	const StageFarClip = MIN_STAGE_FAR_CLIP + (FULL_STAGE_FAR_CLIP - MIN_STAGE_FAR_CLIP) * Unit :: number
	return MaxPerWorker, SubPixelCull, StageFarClip
end

--[=[
	Applies interpreted worker-entity chunking & projection budgets directly onto `CamFrame`.
	@param CamFrame any -- Active renderer `CameraFrame` table.
	@param ScoreOverride number? -- Optional score override in `1..100`.
	@return (number, number, number) -- Applied `(MaxEntitiesPerWorker, SubPixelCullPixels, StageFarClip)`.
]=]
function RenderingRep.ApplyWorkerEntitiesBudget(CamFrame: any, ScoreOverride: number?): (number, number, number)
	const MaxPerWorker: number, SubPixelCull: number, StageFarClip: number =
		RenderingRep.InterpretWorkerEntities(ScoreOverride)
	CamFrame.MaxEntitiesPerWorker = MaxPerWorker
	CamFrame.SubPixelCull = SubPixelCull
	CamFrame.StageFarClip = StageFarClip
	return MaxPerWorker, SubPixelCull, StageFarClip
end

--[=[
	Organizes staged triangle chunks and scanline workload into load-balanced parallel
	worker bands and scattered per-worker slice buffers before handing off to `Rasterizer`.
	@param State any -- Renderer instance state holding staged chunks and scatter descriptors.
	@param ChunkCount number -- Number of staged triangle chunks to scatter.
	@param Height number -- Active frame height in pixels.
	@param WorkerCount number -- Active parallel worker Actor count.
	@return (number, number) -- Current frame dirty scanline range `(CurMinY, CurMaxY)`.
]=]
--[=[
	Binds the client rasterizer's `WorkerPartitionHelper` so `RenderingRep` stays
	completely decoupled from `Players.LocalPlayer` and `PlayerScripts` in `Shared`.

	@param PartitionHelper any -- Client `WorkerPartitionHelper` module table.
]=]
function RenderingRep.BindPartitionHelper(PartitionHelper: any)
	BoundPartitionHelper = PartitionHelper
end

function RenderingRep.OrganizeForParallelism(
	State: any,
	ChunkCount: number,
	Height: number,
	WorkerCount: number
): (number, number)
	const PartitionHelper = BoundPartitionHelper
	if PartitionHelper == nil then
		return 0, -1
	end
	const CurMinY: number, CurMaxY: number = PartitionHelper.PartitionWorkerBands(
		State.RowWorkDiff,
		State.CumulativeWork,
		State.RowToWorker,
		Height,
		WorkerCount,
		State.BandStarts,
		State.BandEnds,
		State.WorkerBandWeights,
		State.PrevDirtyMinY,
		State.PrevDirtyMaxY,
		true
	)
	State.PrevDirtyMinY = CurMinY
	State.PrevDirtyMaxY = CurMaxY

	const ScatterReq = State.ScatterReq
	ScatterReq.ChunkCount = ChunkCount
	ScatterReq.ActiveHeight = Height
	ScatterReq.WorkerCount = WorkerCount
	PartitionHelper.ScatterDualChunksToWorkers(ScatterReq)

	return CurMinY, CurMaxY
end

--[=[
	Updates adaptive per-worker band weights after a parallel frame completes.
	@param State any -- Renderer instance state containing per-worker CPU timings.
]=]
function RenderingRep.UpdateParallelBalance(State: any)
	if BoundPartitionHelper == nil then
		return
	end
	BoundPartitionHelper.UpdateAdaptiveBandWeights(
		State.WorkerBandWeights,
		State.WorkerRasterCpuTimes,
		State.ExpectedWorkers
	)
end

--[=[
	Updates adaptive per-worker stage weights after parallel entity staging completes.
	@param State any -- Renderer instance state containing per-worker stage CPU timings.
]=]
function RenderingRep.UpdateStageBalance(State: any)
	if BoundPartitionHelper == nil or State.WorkerStageWeights == nil or State.WorkerStageCpuTimes == nil then
		return
	end
	BoundPartitionHelper.UpdateAdaptiveBandWeights(
		State.WorkerStageWeights,
		State.WorkerStageCpuTimes,
		State.ExpectedStageChunks
	)
end

ResourceController.BindChannelCurves(CHANNEL_NAME, RenderingRep.GetLoadFraction, RenderingRep.ScoreFromLoadFraction)

return RenderingRep
