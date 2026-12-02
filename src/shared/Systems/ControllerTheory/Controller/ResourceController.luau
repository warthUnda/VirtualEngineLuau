--!strict
--!native
--!optimize 2

--[=[
	@class ResourceController
	Singleton frame-budget controller coordinating `VirtualEngine`'s `Renderer`
	and `Atmosphere` (`Shadows` + `SkyOcclusion`) quality channels.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage
const RunService = game:GetService("RunService") :: RunService

-- Static References --
const ControllerTheoryRoot = script.Parent.Parent

-- Libraries --
const ControllerTheoryConfig =
	require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Configs"):WaitForChild("ControllerTheoryConfig"))
const ControllerTheoryMath = require(ControllerTheoryRoot:WaitForChild("Core"):WaitForChild("ControllerTheoryMath"))
const ResourceControllerHelper = require(script.Parent:WaitForChild("ResourceControllerHelper"))

-- Configs --
const IS_CLIENT = RunService:IsClient() :: boolean
const CONTROLLER_ENABLED = if ControllerTheoryConfig.ControllerEnabled ~= nil
	then ControllerTheoryConfig.ControllerEnabled :: boolean
	else true
const MILLISECONDS_PER_SECOND = 1000 :: number
const INITIAL_TARGET_FRAME_TIME = (1 / ControllerTheoryConfig.ControllerTargetFPS) :: number
const INITIAL_HEADROOM = (ControllerTheoryConfig.ControllerHeadroomMs :: number) / MILLISECONDS_PER_SECOND :: number
const INITIAL_USABLE_FRAME_TIME =
	ControllerTheoryMath.ComputeUsableFrameTime(INITIAL_TARGET_FRAME_TIME, INITIAL_HEADROOM) :: number
const MAX_SCORE = ControllerTheoryConfig.ControllerMaxScore :: number
const INITIAL_SCORE = ControllerTheoryConfig.ControllerInitialScore :: number

export type ControllerWeights = { Renderer: number, Atmosphere: number }
export type ControllerScores = { Renderer: number, Atmosphere: number }
export type ControllerFeedback = { RendererFrameTime: number, AtmosphereFrameTime: number }

export type ControllerSingletonState = {
	Weights: ControllerWeights,
	Scores: ControllerScores,
	RawScores: ControllerScores,
	CeilingScores: ControllerScores,
	Feedback: ControllerFeedback,
	PreviousErrors: ControllerScores,
	RendererChannel: ControllerTheoryMath.ChannelState,
	AtmosphereChannel: ControllerTheoryMath.ChannelState,
	TargetFrameTime: number,
	Headroom: number,
	FreeTimeReserve: number,
	UsableFrameTime: number,
	FreeFrameTime: number,
	FrameStartClock: number,
	WhereInFrame: number,
	TotalFrameTime: number,
	OtherSystemsFrameTime: number,
	OtherMinusTargetFrameTime: number,
	RendererBudget: number,
	AtmosphereBudget: number,
	FrameTick: number,
	Enabled: boolean,
	Initialized: boolean,
}

-- Variables --
local DEFAULT_RENDERER_WEIGHT = ControllerTheoryConfig.ControllerRendererWeight :: number
local DEFAULT_ATMO_WEIGHT = ControllerTheoryConfig.ControllerAtmosphereWeight :: number
local HeartbeatConnection = nil :: RBXScriptConnection?

-- Tables --
const RendererChannelState = ResourceControllerHelper.CreateChannelState()
const AtmosphereChannelState = ResourceControllerHelper.CreateChannelState()

const SingletonState: ControllerSingletonState = {
	Weights = { Renderer = DEFAULT_RENDERER_WEIGHT, Atmosphere = DEFAULT_ATMO_WEIGHT },
	Scores = { Renderer = INITIAL_SCORE, Atmosphere = INITIAL_SCORE },
	RawScores = { Renderer = INITIAL_SCORE, Atmosphere = INITIAL_SCORE },
	CeilingScores = { Renderer = INITIAL_SCORE, Atmosphere = INITIAL_SCORE },
	Feedback = { RendererFrameTime = 0, AtmosphereFrameTime = 0 },
	PreviousErrors = { Renderer = 0, Atmosphere = 0 },
	RendererChannel = RendererChannelState,
	AtmosphereChannel = AtmosphereChannelState,
	TargetFrameTime = INITIAL_TARGET_FRAME_TIME,
	Headroom = INITIAL_HEADROOM,
	FreeTimeReserve = INITIAL_HEADROOM,
	UsableFrameTime = INITIAL_USABLE_FRAME_TIME,
	FreeFrameTime = INITIAL_TARGET_FRAME_TIME,
	FrameStartClock = os.clock(),
	WhereInFrame = 0,
	TotalFrameTime = INITIAL_TARGET_FRAME_TIME,
	OtherSystemsFrameTime = 0,
	OtherMinusTargetFrameTime = -INITIAL_USABLE_FRAME_TIME,
	RendererBudget = DEFAULT_RENDERER_WEIGHT * INITIAL_USABLE_FRAME_TIME,
	AtmosphereBudget = DEFAULT_ATMO_WEIGHT * INITIAL_USABLE_FRAME_TIME,
	FrameTick = 0,
	Enabled = CONTROLLER_ENABLED,
	Initialized = false,
}

local ResourceController = { State = SingletonState }

-- Functions --
-- ============================================================================
-- 1. CHANNEL STATE & FRAME STEPPING
-- ============================================================================

--[=[
	Updates `WhereInFrame` relative to `FrameStartClock`.
	@param NowClockOverride number? -- Optional monotonic clock timestamp override.
	@return number -- Elapsed seconds in the current frame.
]=]
function ResourceController.UpdateWhereInFrame(NowClockOverride: number?): number
	const Elapsed = math.max(0, ((NowClockOverride or os.clock()) :: number) - SingletonState.FrameStartClock) :: number
	SingletonState.WhereInFrame = Elapsed
	return Elapsed
end

--[=[
	Binds custom load-fraction mapping curves for a quality channel.
	@param ChannelName string -- `"Renderer"` or `"Atmosphere"`.
	@param GetLoadFractionFn (number) -> number -- Maps raw score to load fraction.
	@param ScoreFromLoadFractionFn (number) -> number -- Maps load fraction to raw score.
]=]
function ResourceController.BindChannelCurves(
	ChannelName: string,
	GetLoadFractionFn: (number) -> number,
	ScoreFromLoadFractionFn: (number) -> number
)
	const TargetChannel = if ChannelName == "Atmosphere" then AtmosphereChannelState else RendererChannelState
	TargetChannel.GetLoadFraction, TargetChannel.ScoreFromLoadFraction = GetLoadFractionFn, ScoreFromLoadFractionFn
end

--[=[
	Records measured CPU duration for a managed channel and refreshes `WhereInFrame`.
	@param ChannelName string -- `"Renderer"` or `"Atmosphere"`.
	@param ElapsedSeconds number -- Measured CPU work duration in seconds.
]=]
function ResourceController.ReportChannelFeedback(ChannelName: string, ElapsedSeconds: number)
	if not SingletonState.Enabled then
		return
	end
	const ClampedElapsed = math.max(0, ElapsedSeconds) :: number
	if ChannelName == "Atmosphere" then
		SingletonState.Feedback.AtmosphereFrameTime = ClampedElapsed
	else
		SingletonState.Feedback.RendererFrameTime = ClampedElapsed
	end
	SingletonState.WhereInFrame = math.max(0, os.clock() - SingletonState.FrameStartClock)
end

--[=[
	Returns the current clamped integer score (`1..MAX_SCORE`) for the requested channel.
	@param ChannelName string -- `"Renderer"` or `"Atmosphere"`.
	@return number -- Current channel score (`MAX_SCORE` when disabled).
]=]
function ResourceController.GetChannelScore(ChannelName: string): number
	if not SingletonState.Enabled then
		return MAX_SCORE
	end
	return if ChannelName == "Atmosphere" then SingletonState.Scores.Atmosphere else SingletonState.Scores.Renderer
end

--[=[
	Explicitly assigns a channel's raw and integer quality score.
	@param ChannelName string -- `"Renderer"` or `"Atmosphere"`.
	@param NextRawScore number -- Target raw quality score.
]=]
function ResourceController.SetChannelScore(ChannelName: string, NextRawScore: number)
	if NextRawScore ~= NextRawScore then
		return
	end
	const ClampedScore: number, ClampedRaw: number =
		ControllerTheoryMath.ClampScore(NextRawScore), math.clamp(NextRawScore, 1, MAX_SCORE)
	if ChannelName == "Atmosphere" then
		AtmosphereChannelState.RawScore, AtmosphereChannelState.Score = ClampedRaw, ClampedScore
		AtmosphereChannelState.CeilingScore = math.max(AtmosphereChannelState.CeilingScore, ClampedRaw)
		SingletonState.RawScores.Atmosphere, SingletonState.Scores.Atmosphere = ClampedRaw, ClampedScore
		SingletonState.CeilingScores.Atmosphere = AtmosphereChannelState.CeilingScore
	else
		RendererChannelState.RawScore, RendererChannelState.Score = ClampedRaw, ClampedScore
		RendererChannelState.CeilingScore = math.max(RendererChannelState.CeilingScore, ClampedRaw)
		SingletonState.RawScores.Renderer, SingletonState.Scores.Renderer = ClampedRaw, ClampedScore
		SingletonState.CeilingScores.Renderer = RendererChannelState.CeilingScore
	end
end

--[=[
	Allocates remaining frame budget and steps both `Renderer` and `Atmosphere` channels.
	@param TotalFrameDeltaTime number -- Elapsed frame duration in seconds.
]=]
function ResourceController.StepController(TotalFrameDeltaTime: number)
	if not SingletonState.Enabled then
		return
	end
	const TargetDt = SingletonState.TargetFrameTime :: number
	const SafeTotalDt = if TotalFrameDeltaTime > 0 then TotalFrameDeltaTime else TargetDt :: number
	const AtmoTime: number, RendTime: number =
		SingletonState.Feedback.AtmosphereFrameTime, SingletonState.Feedback.RendererFrameTime

	const OtherTime, OtherMinusTarget, RendBudget, AtmoBudget = ControllerTheoryMath.ComputeBudgetAllocation(
		SafeTotalDt,
		AtmoTime,
		RendTime,
		SingletonState.WhereInFrame,
		TargetDt,
		SingletonState.Weights.Renderer,
		SingletonState.Weights.Atmosphere,
		SingletonState.Headroom
	)

	const EffectiveSpan = math.max(SafeTotalDt, SingletonState.WhereInFrame) :: number
	SingletonState.UsableFrameTime = ControllerTheoryMath.ComputeUsableFrameTime(TargetDt, SingletonState.Headroom)
	SingletonState.TotalFrameTime, SingletonState.FreeFrameTime = SafeTotalDt, math.max(0, TargetDt - EffectiveSpan)
	SingletonState.OtherSystemsFrameTime, SingletonState.OtherMinusTargetFrameTime = OtherTime, OtherMinusTarget
	SingletonState.RendererBudget, SingletonState.AtmosphereBudget = RendBudget, AtmoBudget

	ControllerTheoryMath.StepChannel(RendererChannelState, RendBudget, RendTime, TargetDt)
	ControllerTheoryMath.StepChannel(AtmosphereChannelState, AtmoBudget, AtmoTime, TargetDt)

	SingletonState.RawScores.Renderer, SingletonState.Scores.Renderer =
		RendererChannelState.RawScore, RendererChannelState.Score
	SingletonState.CeilingScores.Renderer, SingletonState.PreviousErrors.Renderer =
		RendererChannelState.CeilingScore, RendererChannelState.PreviousError
	SingletonState.RawScores.Atmosphere, SingletonState.Scores.Atmosphere =
		AtmosphereChannelState.RawScore, AtmosphereChannelState.Score
	SingletonState.CeilingScores.Atmosphere, SingletonState.PreviousErrors.Atmosphere =
		AtmosphereChannelState.CeilingScore, AtmosphereChannelState.PreviousError
	SingletonState.FrameTick += 1
end

--[=[
	Marks the start of a frame and optionally steps the previous frame delta.
	@param TotalFrameDeltaTime number? -- Optional previous frame duration in seconds.
]=]
function ResourceController.BeginFrame(TotalFrameDeltaTime: number?)
	if not SingletonState.Enabled then
		return
	end
	const NowClock = os.clock() :: number
	if TotalFrameDeltaTime ~= nil then
		SingletonState.WhereInFrame = math.max(0, NowClock - SingletonState.FrameStartClock)
		ResourceController.StepController(TotalFrameDeltaTime)
	end
	SingletonState.FrameStartClock, SingletonState.WhereInFrame = NowClock, 0
end

--[=[
	Completes the current frame and steps quality channels using active loop and scheduler timings.
	@param SchedulerDeltaTime number -- Frame scheduler delta time in seconds.
]=]
function ResourceController.EndFrame(SchedulerDeltaTime: number)
	if not SingletonState.Enabled then
		return
	end
	const ActiveLoopSpan = math.max(0, os.clock() - SingletonState.FrameStartClock) :: number
	SingletonState.WhereInFrame = ActiveLoopSpan
	const ManagedWork = (SingletonState.Feedback.AtmosphereFrameTime + SingletonState.Feedback.RendererFrameTime) :: number
	ResourceController.StepController(
		ResourceControllerHelper.ResolveEffectiveFrameTime(
			SchedulerDeltaTime,
			math.max(ActiveLoopSpan, ManagedWork),
			SingletonState.TargetFrameTime
		)
	)
end

-- ============================================================================
-- 2. CONTROLLER LIFECYCLE & CONFIGURATION
-- ============================================================================

--[=[
	Initializes the controller singleton and binds server heartbeat stepping if applicable.
]=]
function ResourceController.Initialize()
	if SingletonState.Initialized then
		return
	end
	SingletonState.Initialized, SingletonState.FrameStartClock = true, os.clock()
	HeartbeatConnection = ResourceControllerHelper.SyncServerHeartbeat(
		IS_CLIENT,
		HeartbeatConnection,
		SingletonState,
		ResourceController.StepController
	)
end

--[=[
	Returns whether adaptive frame-budget scaling is currently enabled.
	@return boolean -- True when enabled.
]=]
function ResourceController.IsEnabled(): boolean
	return SingletonState.Enabled
end

--[=[
	Enables or disables adaptive frame-budget scaling, restoring `MAX_SCORE` when disabled.
	@param Enabled boolean -- Desired enabled state.
]=]
function ResourceController.SetEnabled(Enabled: boolean)
	const NextEnabled = Enabled == true
	if SingletonState.Enabled == NextEnabled then
		return
	end
	SingletonState.Enabled = NextEnabled
	if not NextEnabled then
		ResourceControllerHelper.ApplyScorePreset(SingletonState, MAX_SCORE)
	end
	HeartbeatConnection = ResourceControllerHelper.SyncServerHeartbeat(
		IS_CLIENT,
		HeartbeatConnection,
		SingletonState,
		ResourceController.StepController
	)
end

--[=[
	Normalizes and updates channel budget weights.
	@param RendererWeight number -- Relative renderer weight.
	@param AtmosphereWeight number -- Relative atmosphere/shadow weight.
]=]
function ResourceController.SetWeights(RendererWeight: number, AtmosphereWeight: number)
	if
		RendererWeight ~= RendererWeight
		or AtmosphereWeight ~= AtmosphereWeight
		or math.abs(RendererWeight) == math.huge
		or math.abs(AtmosphereWeight) == math.huge
	then
		return
	end
	const ClampedR: number, ClampedA: number = math.max(0, RendererWeight), math.max(0, AtmosphereWeight)
	const WeightSum = ClampedR + ClampedA :: number
	if WeightSum <= 1e-6 then
		return
	end
	SingletonState.Weights.Renderer, SingletonState.Weights.Atmosphere = ClampedR / WeightSum, ClampedA / WeightSum
end

--[=[
	Re-reads `ControllerRendererWeight` / `ControllerAtmosphereWeight` from `ControllerTheoryConfig`
	and applies them as the live and default (`Reset`) weights.
]=]
function ResourceController.ApplyConfigWeights()
	DEFAULT_RENDERER_WEIGHT = ControllerTheoryConfig.ControllerRendererWeight :: number
	DEFAULT_ATMO_WEIGHT = ControllerTheoryConfig.ControllerAtmosphereWeight :: number
	ResourceController.SetWeights(DEFAULT_RENDERER_WEIGHT, DEFAULT_ATMO_WEIGHT)
end

--[=[
	Sets the target frame time in seconds (`1 / TargetFPS`) and recalculates usable frame time.
	@param TargetFrameTimeSeconds number -- Target frame time in seconds.
]=]
function ResourceController.SetTargetFrameTime(TargetFrameTimeSeconds: number)
	if TargetFrameTimeSeconds ~= TargetFrameTimeSeconds or math.abs(TargetFrameTimeSeconds) == math.huge or TargetFrameTimeSeconds <= 0 then
		return
	end
	const NextTarget = math.max(1e-4, TargetFrameTimeSeconds) :: number
	SingletonState.TargetFrameTime = NextTarget
	SingletonState.UsableFrameTime = ControllerTheoryMath.ComputeUsableFrameTime(NextTarget, SingletonState.Headroom)
end

--[=[
	Sets the target frame rate in FPS (`TargetFrameTime = 1 / TargetFps`) and recalculates usable frame time.
	@param TargetFps number -- Target frame rate in frames per second.
]=]
function ResourceController.SetTargetFps(TargetFps: number)
	if TargetFps ~= TargetFps or math.abs(TargetFps) == math.huge or TargetFps <= 0 then
		return
	end
	ResourceController.SetTargetFrameTime(1 / TargetFps)
end

--[=[
	Sets the headroom kept out of the managed budget (`UsableFrameTime = TargetFrameTime - Headroom`).
	@param HeadroomMilliseconds number -- Headroom in milliseconds (`5` = 5 ms).
]=]
function ResourceController.SetHeadroomMs(HeadroomMilliseconds: number)
	if HeadroomMilliseconds ~= HeadroomMilliseconds or math.abs(HeadroomMilliseconds) == math.huge then
		return
	end
	const HeadroomSeconds = math.max(0, HeadroomMilliseconds) / MILLISECONDS_PER_SECOND :: number
	SingletonState.Headroom = HeadroomSeconds
	SingletonState.FreeTimeReserve = HeadroomSeconds
	SingletonState.UsableFrameTime = ControllerTheoryMath.ComputeUsableFrameTime(SingletonState.TargetFrameTime, HeadroomSeconds)
end

--[=[
	Backward-compatible alias for `SetHeadroomMs`.
	@param ReserveMilliseconds number -- Reserve/headroom in milliseconds (`4` = 4 ms).
]=]
function ResourceController.SetFreeTimeReserveMs(ReserveMilliseconds: number)
	ResourceController.SetHeadroomMs(ReserveMilliseconds)
end

--[=[
	Returns the current usable managed frame budget in seconds (`TargetFrameTime - Headroom`).
	@return number -- Usable frame time in seconds.
]=]
function ResourceController.GetUsableFrameTime(): number
	return SingletonState.UsableFrameTime
end

--[=[
	Resets controller weights, channel scores, target timings, and heartbeat bindings to defaults.
]=]
function ResourceController.Reset()
	const TargetFps = math.max(1, ControllerTheoryConfig.ControllerTargetFPS :: number) :: number
	const TargetDt = (1 / TargetFps) :: number
	const Headroom = math.max(0, (ControllerTheoryConfig.ControllerHeadroomMs :: number) / MILLISECONDS_PER_SECOND) :: number
	const UsableDt = ControllerTheoryMath.ComputeUsableFrameTime(TargetDt, Headroom) :: number
	SingletonState.Weights.Renderer, SingletonState.Weights.Atmosphere = DEFAULT_RENDERER_WEIGHT, DEFAULT_ATMO_WEIGHT
	ResourceControllerHelper.ApplyScorePreset(SingletonState, INITIAL_SCORE)
	SingletonState.TargetFrameTime, SingletonState.Headroom, SingletonState.FreeTimeReserve = TargetDt, Headroom, Headroom
	SingletonState.UsableFrameTime, SingletonState.FreeFrameTime = UsableDt, TargetDt
	SingletonState.FrameStartClock, SingletonState.WhereInFrame, SingletonState.TotalFrameTime = os.clock(), 0, TargetDt
	SingletonState.OtherSystemsFrameTime, SingletonState.OtherMinusTargetFrameTime = 0, -UsableDt
	SingletonState.RendererBudget, SingletonState.AtmosphereBudget =
		DEFAULT_RENDERER_WEIGHT * UsableDt, DEFAULT_ATMO_WEIGHT * UsableDt
	SingletonState.FrameTick, SingletonState.Enabled = 0, CONTROLLER_ENABLED
	HeartbeatConnection = ResourceControllerHelper.SyncServerHeartbeat(
		IS_CLIENT,
		HeartbeatConnection,
		SingletonState,
		ResourceController.StepController
	)
end

return ResourceController
