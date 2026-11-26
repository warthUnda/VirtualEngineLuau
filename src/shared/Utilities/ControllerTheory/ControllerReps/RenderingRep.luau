--!strict
--!native
--!optimize 2

--[=[
	@class RenderingRep
	System representative for Software Rendering inside ControllerTheory.
	Owns Renderer score/feedback binding, area-fraction plant curve mapping, and
	area-proportional viewport resolution interpretation.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const ControllerTheoryRoot = script.Parent.Parent

-- Libraries --
const SystemsConfigs = require(SharedFolder:WaitForChild("SystemsConfigs"))
const ControllerTheoryMath = require(ControllerTheoryRoot:WaitForChild("Core"):WaitForChild("ControllerTheoryMath"))
const ResourceController = require(ControllerTheoryRoot:WaitForChild("Controller"):WaitForChild("ResourceController"))

-- Configs --
const CHANNEL_NAME = "Renderer" :: string
const MIN_SCORE = SystemsConfigs.ControllerMinScore :: number
const MAX_SCORE = SystemsConfigs.ControllerMaxScore :: number
const MIN_RES_SCALE = SystemsConfigs.ControllerMinResolutionScale :: number
const MIN_AREA_FRACTION = MIN_RES_SCALE * MIN_RES_SCALE :: number
const RES_STEP = math.max(1, SystemsConfigs.ControllerResolutionStep :: number) :: number
const MIN_VIEWPORT_DIM = SystemsConfigs.ControllerMinViewportDim :: number
const EQUILIBRIUM_BUDGET_RATIO = (SystemsConfigs.ControllerEquilibriumBudgetRatio or 0.82) :: number
const UP_GAIN = (SystemsConfigs.ControllerUpGain or 0.014) :: number
const MAX_RISE_PER_FRAME = (SystemsConfigs.ControllerMaxRisePerFrame or 0.0055) :: number
const UPSCALE_DEADBAND = (SystemsConfigs.ControllerUpscaleHeadroomDeadband or 0.08) :: number
const TARGET_FRAME_TIME = math.max(1e-5, (SystemsConfigs.ControllerTargetFrameTime or (1 / 60)) :: number) :: number

export type ResolutionDownscaleHandler = (TargetScore: number, OverLimitSeconds: number) -> ()

-- Variables --
local LastFrameElapsedSeconds = 0 :: number
local LastCompletedTriangleCount = 0 :: number
local LastTriangleAmount = 0 :: number
local LastTriangleBufferSize = 0 :: number
local LastEstimatedProjected = 0 :: number
local LocalRendererScore = (SystemsConfigs.ControllerInitialScore or MAX_SCORE) :: number
local ResolutionHandlers: { [any]: ResolutionDownscaleHandler } = {}

-- Tables --
local RenderingRep = {}

-- Functions --
-- ============================================================================
-- 1. RENDERER CHANNEL CURVES, CONTROLLER FEEDBACK & RESOLUTION INTERPRETER
-- ============================================================================

--[=[
	Maps a 1..100 Renderer score to its active pixel area fraction in [MIN_AREA_FRACTION, 1.0].
	@param RawScore number -- Continuous Renderer score in [1, 100].
	@return number -- Active pixel area fraction in (0, 1].
]=]
function RenderingRep.GetLoadFraction(RawScore: number): number
	const Clamped = math.clamp(RawScore, MIN_SCORE, MAX_SCORE) :: number
	const Unit = (Clamped - MIN_SCORE) / (MAX_SCORE - MIN_SCORE) :: number
	return MIN_AREA_FRACTION + (1 - MIN_AREA_FRACTION) * Unit
end

--[=[
	Inverts a target Renderer pixel area fraction back into a continuous 1..100 Renderer score.
	@param LoadFraction number -- Target pixel area fraction.
	@return number -- Continuous Renderer score in [1, 100].
]=]
function RenderingRep.ScoreFromLoadFraction(LoadFraction: number): number
	const ClampedArea = math.clamp(LoadFraction, MIN_AREA_FRACTION, 1.0) :: number
	const Unit = (ClampedArea - MIN_AREA_FRACTION) / (1 - MIN_AREA_FRACTION) :: number
	return MIN_SCORE + (MAX_SCORE - MIN_SCORE) * Unit
end

--[=[
	Returns the current 1..100 ControllerTheory allocation score for the Renderer.
	@return number -- Integer score in [1, 100].
]=]
function RenderingRep.GetScore(): number
	if ResourceController.IsEnabled() then
		return ResourceController.GetChannelScore(CHANNEL_NAME)
	end
	return ControllerTheoryMath.ClampScore(LocalRendererScore)
end

--[=[
	Returns the current normalized runtime weight assigned to the Renderer channel.
	@return number -- Runtime Renderer weight in [0, 1].
]=]
function RenderingRep.GetWeight(): number
	return ResourceController.State.Weights.Renderer
end

--[=[
	Binds or unbinds a renderer resolution/EditableImage downscale handler invoked during ReportFeedback.
	@param Key any -- Owner key (e.g. Renderer instance).
	@param Handler ResolutionDownscaleHandler? -- Callback receiving (TargetScore, OverLimitSeconds), or nil to unbind.
]=]
function RenderingRep.BindResolutionHandler(Key: any, Handler: ResolutionDownscaleHandler?)
	ResolutionHandlers[Key] = Handler
end

--[=[
	Reports renderer feedback.
	- Pre-dispatch (TriangleInfo ~= nil): reads the triangle info buffer via ReportTriangleFeedback,
	  predicts budget overrun, and instantly downscales LocalRendererScore + bound EditableImage/resolution handlers.
	- End-of-frame (TriangleInfo == nil): never downscales from end elapsed time; only performs
	  gradual upscaling when there is positive frame-budget headroom.
	@param ElapsedSeconds number -- Measured renderer duration in seconds.
	@param TriangleInfo buffer? -- Optional pre-dispatch buffer containing triangle info (u32 TriangleAmount at offset 0).
]=]
function RenderingRep.ReportFeedback(ElapsedSeconds: number, TriangleInfo: buffer?)
	const RendererBudgetLimit = math.max(1e-6, ResourceController.State.RendererBudget) :: number
	const CurrentScore = if ResourceController.IsEnabled()
		then RenderingRep.GetScore()
		else LocalRendererScore :: number

	if TriangleInfo ~= nil then
		-- Pre-dispatch proactive path: do NOT overwrite LastFrameElapsedSeconds with pre-dispatch setup time!
		const PreDispatchElapsed = math.max(0, ElapsedSeconds) :: number
		const BufferSize = buffer.len(TriangleInfo) :: number
		const TriangleAmount = (if BufferSize >= 4 then buffer.readu32(TriangleInfo, 0) else 0) :: number
		const LoadFraction = RenderingRep.GetLoadFraction(CurrentScore) :: number
		-- Cheap sloppy projection estimate: ~50% front-facing * current area load fraction
		const EstimatedProjected = math.floor(TriangleAmount * 0.5 * LoadFraction + 0.5) :: number
		const _, _, OverLimitSeconds =
			RenderingRep.ReportTriangleFeedback(TriangleAmount, PreDispatchElapsed, TriangleInfo, EstimatedProjected)

		if OverLimitSeconds > 0 then
			const PredictedTotalLoad = RendererBudgetLimit + OverLimitSeconds :: number
			const SafeBudget = RendererBudgetLimit * EQUILIBRIUM_BUDGET_RATIO :: number
			const TargetLoadFraction = LoadFraction * (SafeBudget / math.max(1e-6, PredictedTotalLoad)) :: number
			LocalRendererScore = math.clamp(RenderingRep.ScoreFromLoadFraction(TargetLoadFraction), MIN_SCORE, MAX_SCORE)
		else
			LocalRendererScore = math.clamp(CurrentScore, MIN_SCORE, MAX_SCORE)
		end

		const TargetScore = ControllerTheoryMath.ClampScore(LocalRendererScore) :: number
		for _, Handler in ResolutionHandlers do
			Handler(TargetScore, OverLimitSeconds)
		end
		return
	end

	-- End-of-frame path: record true completed frame duration and upscale only (no reactive downscaling)
	LastFrameElapsedSeconds = math.max(0, ElapsedSeconds)
	if LastTriangleAmount > 0 then
		LastCompletedTriangleCount = LastTriangleAmount
	end
	ResourceController.ReportChannelFeedback(CHANNEL_NAME, LastFrameElapsedSeconds)

	const NormalizedError = (RendererBudgetLimit - LastFrameElapsedSeconds) / TARGET_FRAME_TIME :: number
	if NormalizedError > UPSCALE_DEADBAND and CurrentScore < MAX_SCORE then
		const RiseStep = math.clamp(UP_GAIN * NormalizedError, 0.0005, MAX_RISE_PER_FRAME) :: number
		LocalRendererScore = math.clamp(CurrentScore + RiseStep, MIN_SCORE, MAX_SCORE)
	else
		LocalRendererScore = math.clamp(CurrentScore, MIN_SCORE, MAX_SCORE)
	end
end

--[=[
	Predicts incoming frame render load using the last completed frame's elapsed time, pre-dispatch
	elapsed time, and the passed-in triangle info buffer, returning how much it exceeds RendererBudget.
	@param TriangleAmount number -- Number of triangles incoming for this frame.
	@param ElapsedSeconds number? -- Pre-dispatch elapsed time already spent in this frame (seconds).
	@param TriangleInfo buffer? -- Optional buffer passed from ReportFeedback.
	@param EstimatedProjected number? -- Optional sloppy estimate of projected triangles.
	@return (number, buffer?, number) -- (Last completed frame elapsed seconds, TriangleInfo buffer, predicted seconds over RendererBudget).
]=]
function RenderingRep.ReportTriangleFeedback(
	TriangleAmount: number,
	ElapsedSeconds: number?,
	TriangleInfo: buffer?,
	EstimatedProjected: number?
): (number, buffer?, number)
	const PreDispatchElapsed = if ElapsedSeconds ~= nil then math.max(0, ElapsedSeconds) else 0 :: number
	const LastCompletedElapsed = (
		if LastFrameElapsedSeconds > 0
			then LastFrameElapsedSeconds
			else ResourceController.State.Feedback.RendererFrameTime
	) :: number
	LastTriangleAmount = math.max(0, TriangleAmount)
	LastTriangleBufferSize = if TriangleInfo ~= nil then buffer.len(TriangleInfo) else 0

	local BufferEntryCount = 0 :: number
	local BufferWordSum = 0 :: number
	if TriangleInfo ~= nil and LastTriangleBufferSize >= 4 then
		for Offset = 0, LastTriangleBufferSize - 4, 4 do
			BufferWordSum += buffer.readu32(TriangleInfo, Offset)
			BufferEntryCount += 1
		end
	end

	const LoadFraction = RenderingRep.GetLoadFraction(RenderingRep.GetScore()) :: number
	if EstimatedProjected ~= nil then
		LastEstimatedProjected = math.max(0, EstimatedProjected)
	else
		const BaseTriangles = if BufferEntryCount > 0 and LastTriangleAmount == 0
			then BufferWordSum
			else LastTriangleAmount
		LastEstimatedProjected = math.floor(BaseTriangles * 0.5 * LoadFraction + 0.5)
	end

	const RendererBudgetLimit = math.max(1e-6, ResourceController.State.RendererBudget) :: number
	local PredictedRasterTime = LastCompletedElapsed :: number
	if LastCompletedElapsed > 0 and LastCompletedTriangleCount > 0 and LastTriangleAmount > 0 then
		const TriangleRatio = LastTriangleAmount / LastCompletedTriangleCount :: number
		PredictedRasterTime = LastCompletedElapsed * math.max(1.0, TriangleRatio)
	elseif LastCompletedElapsed <= 0 and LastTriangleAmount > 0 then
		-- Cold-start fallback before first completed frame feedback arrives
		PredictedRasterTime = LastTriangleAmount * LoadFraction * 2e-6
	end

	const PredictedTotalLoad = PreDispatchElapsed + PredictedRasterTime :: number
	const OverLimitSeconds = math.max(0, PredictedTotalLoad - RendererBudgetLimit) :: number

	return LastCompletedElapsed, TriangleInfo, OverLimitSeconds
end

--[=[
	Converts the current (or overridden) 1..100 renderer score into area-proportional scaled viewport
	dimensions so total rasterized pixel count scales linearly with the controller's score.
	@param BaseWidth number -- Native 100% viewport width in pixels.
	@param BaseHeight number -- Native 100% viewport height in pixels.
	@param ScoreOverride number? -- Optional explicit 1..100 score (defaults to RenderingRep.GetScore()).
	@return (number, number, number) -- (ScaledWidth, ScaledHeight, LinearScale).
]=]
function RenderingRep.Interpret(BaseWidth: number, BaseHeight: number, ScoreOverride: number?): (number, number, number)
	const TargetScore = if ScoreOverride ~= nil
		then ScoreOverride
		else RenderingRep.GetScore() :: number
	const ClampedScore = ControllerTheoryMath.ClampScore(TargetScore) :: number
	if ClampedScore >= 100 then
		return BaseWidth, BaseHeight, 1.0
	end

	const NormalizedUnit = (ClampedScore - MIN_SCORE) / (MAX_SCORE - MIN_SCORE) :: number
	const AreaFraction = MIN_AREA_FRACTION + (1 - MIN_AREA_FRACTION) * NormalizedUnit :: number
	const LinearScale = math.sqrt(AreaFraction) :: number

	const FloorWidth = math.min(BaseWidth, MIN_VIEWPORT_DIM) :: number
	const FloorHeight = math.min(BaseHeight, MIN_VIEWPORT_DIM) :: number
	const QuantizedWidth = math.floor((BaseWidth * LinearScale) / RES_STEP + 0.5) * RES_STEP :: number
	const QuantizedHeight = math.floor((BaseHeight * LinearScale) / RES_STEP + 0.5) * RES_STEP :: number

	const ScaledWidth = math.clamp(QuantizedWidth, FloorWidth, BaseWidth) :: number
	const ScaledHeight = math.clamp(QuantizedHeight, FloorHeight, BaseHeight) :: number
	return ScaledWidth, ScaledHeight, LinearScale
end

ResourceController.BindChannelCurves(CHANNEL_NAME, RenderingRep.GetLoadFraction, RenderingRep.ScoreFromLoadFraction)

return RenderingRep
