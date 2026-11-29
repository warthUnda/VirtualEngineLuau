--!strict
--!native
--!optimize 2

--[=[
	@class ResourceController
	Singleton frame-budget controller coordinating `VirtualEngine`'s `Renderer`
	and `Atmosphere` (`Shadows` + `SkyOcclusion`) quality channels.
]=]

const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage
const RunService = game:GetService("RunService") :: RunService

const IS_CLIENT = RunService:IsClient() :: boolean
const ControllerTheoryRoot = script.Parent.Parent
const ControllerTheoryConfig =
	require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Configs"):WaitForChild("ControllerTheoryConfig"))
const ControllerTheoryMath = require(ControllerTheoryRoot:WaitForChild("Core"):WaitForChild("ControllerTheoryMath"))
const ResourceControllerHelper = require(script.Parent:WaitForChild("ResourceControllerHelper"))

const CONTROLLER_ENABLED = if ControllerTheoryConfig.ControllerEnabled ~= nil
	then ControllerTheoryConfig.ControllerEnabled :: boolean
	else true
const MILLISECONDS_PER_SECOND = 1000 :: number
const TARGET_FRAME_TIME = (1 / ControllerTheoryConfig.ControllerTargetFPS) :: number
local FREE_TIME_RESERVE = (ControllerTheoryConfig.ControllerFreeTimeReserve :: number) / MILLISECONDS_PER_SECOND
local USABLE_FRAME_TIME = math.max(1e-4, TARGET_FRAME_TIME - FREE_TIME_RESERVE) :: number
local DEFAULT_RENDERER_WEIGHT = ControllerTheoryConfig.ControllerRendererWeight :: number
local DEFAULT_ATMO_WEIGHT = ControllerTheoryConfig.ControllerAtmosphereWeight :: number
const MAX_SCORE = ControllerTheoryConfig.ControllerMaxScore :: number
const INITIAL_SCORE = ControllerTheoryConfig.ControllerInitialScore :: number

export type ControllerWeights = { Renderer: number, Atmosphere: number }
export type ControllerScores = { Renderer: number, Atmosphere: number }
export type ControllerFeedback = { RendererFrameTime: number, AtmosphereFrameTime: number }

export type ControllerSingletonState = {
	Weights: ControllerWeights, Scores: ControllerScores,
	RawScores: ControllerScores, CeilingScores: ControllerScores,
	Feedback: ControllerFeedback, PreviousErrors: ControllerScores,
	RendererChannel: ControllerTheoryMath.ChannelState,
	AtmosphereChannel: ControllerTheoryMath.ChannelState,
	TargetFrameTime: number, FreeTimeReserve: number, FreeFrameTime: number,
	FrameStartClock: number, WhereInFrame: number, TotalFrameTime: number,
	OtherSystemsFrameTime: number, OtherMinusTargetFrameTime: number,
	RendererBudget: number, AtmosphereBudget: number,
	FrameTick: number, Enabled: boolean, Initialized: boolean,
}

local HeartbeatConnection = nil :: RBXScriptConnection?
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
	TargetFrameTime = TARGET_FRAME_TIME,
	FreeTimeReserve = FREE_TIME_RESERVE,
	FreeFrameTime = TARGET_FRAME_TIME,
	FrameStartClock = os.clock(),
	WhereInFrame = 0,
	TotalFrameTime = TARGET_FRAME_TIME,
	OtherSystemsFrameTime = 0,
	OtherMinusTargetFrameTime = -USABLE_FRAME_TIME,
	RendererBudget = DEFAULT_RENDERER_WEIGHT * USABLE_FRAME_TIME,
	AtmosphereBudget = DEFAULT_ATMO_WEIGHT * USABLE_FRAME_TIME,
	FrameTick = 0,
	Enabled = CONTROLLER_ENABLED,
	Initialized = false,
}

local ResourceController = { State = SingletonState }

function ResourceController.UpdateWhereInFrame(NowClockOverride: number?): number
	const Elapsed = math.max(0, ((NowClockOverride or os.clock()) :: number) - SingletonState.FrameStartClock) :: number
	SingletonState.WhereInFrame = Elapsed
	return Elapsed
end

function ResourceController.BindChannelCurves(
	ChannelName: string, GetLoadFractionFn: (number) -> number, ScoreFromLoadFractionFn: (number) -> number
)
	const TargetChannel = if ChannelName == "Atmosphere" then AtmosphereChannelState else RendererChannelState
	TargetChannel.GetLoadFraction, TargetChannel.ScoreFromLoadFraction = GetLoadFractionFn, ScoreFromLoadFractionFn
end

function ResourceController.ReportChannelFeedback(ChannelName: string, ElapsedSeconds: number)
	if not SingletonState.Enabled then return end
	const ClampedElapsed = math.max(0, ElapsedSeconds) :: number
	if ChannelName == "Atmosphere" then
		SingletonState.Feedback.AtmosphereFrameTime = ClampedElapsed
	else
		SingletonState.Feedback.RendererFrameTime = ClampedElapsed
	end
	SingletonState.WhereInFrame = math.max(0, os.clock() - SingletonState.FrameStartClock)
end

function ResourceController.GetChannelScore(ChannelName: string): number
	if not SingletonState.Enabled then return MAX_SCORE end
	return if ChannelName == "Atmosphere" then SingletonState.Scores.Atmosphere else SingletonState.Scores.Renderer
end

function ResourceController.SetChannelScore(ChannelName: string, NextRawScore: number)
	if NextRawScore ~= NextRawScore then return end
	const ClampedScore, ClampedRaw = ControllerTheoryMath.ClampScore(NextRawScore), math.clamp(NextRawScore, 1, MAX_SCORE)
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

function ResourceController.StepController(TotalFrameDeltaTime: number)
	if not SingletonState.Enabled then return end
	const TargetDt = SingletonState.TargetFrameTime :: number
	const SafeTotalDt = if TotalFrameDeltaTime > 0 then TotalFrameDeltaTime else TargetDt :: number
	const AtmoTime, RendTime = SingletonState.Feedback.AtmosphereFrameTime, SingletonState.Feedback.RendererFrameTime

	const OtherTime, OtherMinusTarget, RendBudget, AtmoBudget = ControllerTheoryMath.ComputeBudgetAllocation(
		SafeTotalDt, AtmoTime, RendTime, SingletonState.WhereInFrame, TargetDt,
		SingletonState.Weights.Renderer, SingletonState.Weights.Atmosphere, SingletonState.FreeTimeReserve
	)

	const EffectiveSpan = math.max(SafeTotalDt, SingletonState.WhereInFrame) :: number
	SingletonState.TotalFrameTime, SingletonState.FreeFrameTime = SafeTotalDt, math.max(0, TargetDt - EffectiveSpan)
	SingletonState.OtherSystemsFrameTime, SingletonState.OtherMinusTargetFrameTime = OtherTime, OtherMinusTarget
	SingletonState.RendererBudget, SingletonState.AtmosphereBudget = RendBudget, AtmoBudget

	ControllerTheoryMath.StepChannel(RendererChannelState, RendBudget, RendTime, TargetDt)
	ControllerTheoryMath.StepChannel(AtmosphereChannelState, AtmoBudget, AtmoTime, TargetDt)

	SingletonState.RawScores.Renderer, SingletonState.Scores.Renderer = RendererChannelState.RawScore, RendererChannelState.Score
	SingletonState.CeilingScores.Renderer, SingletonState.PreviousErrors.Renderer = RendererChannelState.CeilingScore, RendererChannelState.PreviousError
	SingletonState.RawScores.Atmosphere, SingletonState.Scores.Atmosphere = AtmosphereChannelState.RawScore, AtmosphereChannelState.Score
	SingletonState.CeilingScores.Atmosphere, SingletonState.PreviousErrors.Atmosphere = AtmosphereChannelState.CeilingScore, AtmosphereChannelState.PreviousError
	SingletonState.FrameTick += 1
end

function ResourceController.BeginFrame(TotalFrameDeltaTime: number?)
	if not SingletonState.Enabled then return end
	const NowClock = os.clock() :: number
	if TotalFrameDeltaTime ~= nil then
		SingletonState.WhereInFrame = math.max(0, NowClock - SingletonState.FrameStartClock)
		ResourceController.StepController(TotalFrameDeltaTime)
	end
	SingletonState.FrameStartClock, SingletonState.WhereInFrame = NowClock, 0
end

function ResourceController.EndFrame(SchedulerDeltaTime: number)
	if not SingletonState.Enabled then return end
	const ActiveLoopSpan = math.max(0, os.clock() - SingletonState.FrameStartClock) :: number
	SingletonState.WhereInFrame = ActiveLoopSpan
	const ManagedWork = SingletonState.Feedback.AtmosphereFrameTime + SingletonState.Feedback.RendererFrameTime :: number
	ResourceController.StepController(
		ResourceControllerHelper.ResolveEffectiveFrameTime(SchedulerDeltaTime, math.max(ActiveLoopSpan, ManagedWork), SingletonState.TargetFrameTime)
	)
end

function ResourceController.Initialize()
	if SingletonState.Initialized then return end
	SingletonState.Initialized, SingletonState.FrameStartClock = true, os.clock()
	HeartbeatConnection = ResourceControllerHelper.SyncServerHeartbeat(IS_CLIENT, HeartbeatConnection, SingletonState, ResourceController.StepController)
end

function ResourceController.IsEnabled(): boolean
	return SingletonState.Enabled
end

function ResourceController.SetEnabled(Enabled: boolean)
	const NextEnabled = Enabled == true
	if SingletonState.Enabled == NextEnabled then return end
	SingletonState.Enabled = NextEnabled
	if not NextEnabled then ResourceControllerHelper.ApplyScorePreset(SingletonState, MAX_SCORE) end
	HeartbeatConnection = ResourceControllerHelper.SyncServerHeartbeat(IS_CLIENT, HeartbeatConnection, SingletonState, ResourceController.StepController)
end

function ResourceController.SetWeights(RendererWeight: number, AtmosphereWeight: number)
	if RendererWeight ~= RendererWeight or AtmosphereWeight ~= AtmosphereWeight or math.abs(RendererWeight) == math.huge or math.abs(AtmosphereWeight) == math.huge then
		return
	end
	const ClampedR, ClampedA = math.max(0, RendererWeight), math.max(0, AtmosphereWeight)
	const WeightSum = ClampedR + ClampedA :: number
	if WeightSum <= 1e-6 then return end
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
	Sets the free-time reserve kept out of the managed budget.

	@param ReserveMilliseconds number -- Reserve in milliseconds (`4` = 4 ms).
]=]
function ResourceController.SetFreeTimeReserveMs(ReserveMilliseconds: number)
	const ReserveSeconds = math.max(0, ReserveMilliseconds) / MILLISECONDS_PER_SECOND :: number
	FREE_TIME_RESERVE = ReserveSeconds
	USABLE_FRAME_TIME = math.max(1e-4, TARGET_FRAME_TIME - ReserveSeconds)
	SingletonState.FreeTimeReserve = ReserveSeconds
end

function ResourceController.Reset()
	SingletonState.Weights.Renderer, SingletonState.Weights.Atmosphere = DEFAULT_RENDERER_WEIGHT, DEFAULT_ATMO_WEIGHT
	ResourceControllerHelper.ApplyScorePreset(SingletonState, INITIAL_SCORE)
	SingletonState.TargetFrameTime, SingletonState.FreeTimeReserve, SingletonState.FreeFrameTime = TARGET_FRAME_TIME, FREE_TIME_RESERVE, TARGET_FRAME_TIME
	SingletonState.FrameStartClock, SingletonState.WhereInFrame, SingletonState.TotalFrameTime = os.clock(), 0, TARGET_FRAME_TIME
	SingletonState.OtherSystemsFrameTime, SingletonState.OtherMinusTargetFrameTime = 0, -USABLE_FRAME_TIME
	SingletonState.RendererBudget, SingletonState.AtmosphereBudget = DEFAULT_RENDERER_WEIGHT * USABLE_FRAME_TIME, DEFAULT_ATMO_WEIGHT * USABLE_FRAME_TIME
	SingletonState.FrameTick, SingletonState.Enabled = 0, CONTROLLER_ENABLED
	HeartbeatConnection = ResourceControllerHelper.SyncServerHeartbeat(IS_CLIENT, HeartbeatConnection, SingletonState, ResourceController.StepController)
end

return ResourceController
