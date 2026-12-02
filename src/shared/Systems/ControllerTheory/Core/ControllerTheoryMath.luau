--!strict
--!native
--!optimize 2

--[=[
	@class ControllerTheoryMath
	Pure closed-loop PD + ceiling-probe budget allocation and channel stepping math.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Libraries --
const ControllerTheoryConfig =
	require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Configs"):WaitForChild("ControllerTheoryConfig"))

-- Configs --
const MIN_SCORE = ControllerTheoryConfig.ControllerMinScore :: number
const MAX_SCORE = ControllerTheoryConfig.ControllerMaxScore :: number
const MILLISECONDS_PER_SECOND = 1000 :: number
const DOWN_GAIN = ControllerTheoryConfig.ControllerDownGain :: number
const UP_GAIN = ControllerTheoryConfig.ControllerUpGain :: number
const DERIVATIVE_GAIN = ControllerTheoryConfig.ControllerDerivativeGain :: number
const ERROR_DEADBAND = ControllerTheoryConfig.ControllerErrorDeadband :: number
const UPSCALE_DEADBAND = ControllerTheoryConfig.ControllerUpscaleHeadroomDeadband :: number
const MAX_DROP_PER_FRAME = ControllerTheoryConfig.ControllerMaxDropPerFrame :: number
const MAX_RISE_PER_FRAME = ControllerTheoryConfig.ControllerMaxRisePerFrame :: number
const EQUILIBRIUM_BUDGET_RATIO = ControllerTheoryConfig.ControllerEquilibriumBudgetRatio :: number
const BASE_HOLD_FRAMES = ControllerTheoryConfig.ControllerBaseCeilingHoldFrames :: number
const MAX_HOLD_FRAMES = ControllerTheoryConfig.ControllerMaxCeilingHoldFrames :: number
const CEILING_PROBE_STEP = ControllerTheoryConfig.ControllerCeilingProbeStep :: number
const CEILING_UNLOCK_RATIO = ControllerTheoryConfig.ControllerCeilingUnlockRatio :: number

export type LoadFractionFn = (RawScore: number) -> number
export type ScoreFromLoadFn = (LoadFraction: number) -> number

export type ChannelState = {
	RawScore: number,
	Score: number,
	PreviousError: number,
	CeilingScore: number,
	CeilingUnitCost: number,
	StableFrames: number,
	HoldTargetFrames: number,
	ProbingCeiling: boolean,
	GetLoadFraction: LoadFractionFn?,
	ScoreFromLoadFraction: ScoreFromLoadFn?,
}

-- Tables --
local ControllerTheoryMath = {}

-- Local Functions --
local function defaultLoadFraction(RawScore: number): number
	return math.clamp(RawScore, MIN_SCORE, MAX_SCORE) / MAX_SCORE
end

local function defaultScoreFromLoad(LoadFraction: number): number
	return math.clamp(LoadFraction * MAX_SCORE, MIN_SCORE, MAX_SCORE)
end

-- Functions --
-- ============================================================================
-- 1. BUDGET ALLOCATION & CHANNEL STEPPING
-- ============================================================================

--[=[
	Rounds and clamps a raw quality score to `[MIN_SCORE, MAX_SCORE]` (`NaN` -> `MAX_SCORE`).
	@param Score number -- Raw quality score.
	@return number -- Integer score clamped to `[MIN_SCORE, MAX_SCORE]`.
]=]
function ControllerTheoryMath.ClampScore(Score: number): number
	if Score ~= Score then
		return MAX_SCORE
	end
	return math.clamp(math.floor(Score + 0.5), MIN_SCORE, MAX_SCORE)
end

--[=[
	Computes usable frame budget in seconds (`max(1e-4, TargetFrameTime - HeadroomSeconds)`).
	@param TargetFrameTime number -- Target frame duration in seconds (`1 / TargetFPS`).
	@param HeadroomSeconds number -- Reserved headroom in seconds.
	@return number -- Usable managed frame budget in seconds.
]=]
function ControllerTheoryMath.ComputeUsableFrameTime(TargetFrameTime: number, HeadroomSeconds: number): number
	const SafeTarget = math.max(1e-4, TargetFrameTime) :: number
	const SafeHeadroom = math.max(0, HeadroomSeconds) :: number
	return math.max(1e-4, SafeTarget - SafeHeadroom)
end

--[=[
	Computes non-managed frame overhead and distributes remaining usable budget
	(`TargetFrameTime - Headroom - OtherSystemsTime`) between `Renderer` and
	`Atmosphere` channels with mutual slack sharing.
	@param TotalFrameTime number -- Total elapsed frame duration in seconds.
	@param AtmosphereFrameTime number -- Measured atmosphere CPU duration in seconds.
	@param RendererFrameTime number -- Measured renderer CPU duration in seconds.
	@param WhereInFrame number -- Elapsed seconds since `FrameStartClock`.
	@param TargetFrameTime number -- Target frame duration in seconds.
	@param RendererWeight number -- Relative renderer channel weight.
	@param AtmosphereWeight number -- Relative atmosphere channel weight.
	@param HeadroomSeconds number? -- Optional headroom override in seconds.
	@return (number, number, number, number) -- `(OtherSystemsTime, OtherMinusTarget, RendererBudget, AtmosphereBudget)`.
]=]
function ControllerTheoryMath.ComputeBudgetAllocation(
	TotalFrameTime: number,
	AtmosphereFrameTime: number,
	RendererFrameTime: number,
	WhereInFrame: number,
	TargetFrameTime: number,
	RendererWeight: number,
	AtmosphereWeight: number,
	HeadroomSeconds: number?
): (number, number, number, number)
	const SafeTotal = math.max(0, TotalFrameTime) :: number
	const SafeAtmo = math.max(0, AtmosphereFrameTime) :: number
	const SafeRenderer = math.max(0, RendererFrameTime) :: number
	const SafeWhere = math.max(0, WhereInFrame) :: number
	const DefaultHeadroom = (ControllerTheoryConfig.ControllerHeadroomMs :: number) / MILLISECONDS_PER_SECOND :: number
	const SafeHeadroom = math.max(0, (HeadroomSeconds or DefaultHeadroom) :: number) :: number
	const UsableTargetTime = ControllerTheoryMath.ComputeUsableFrameTime(TargetFrameTime, SafeHeadroom) :: number
	const ManagedSum = SafeAtmo + SafeRenderer :: number

	const EffectiveFrameSpan = math.max(SafeTotal, SafeWhere) :: number
	const OtherSystemsTime = math.max(0, EffectiveFrameSpan - ManagedSum) :: number
	const OtherMinusTarget = OtherSystemsTime - UsableTargetTime :: number
	const AvailableManagedBudget = -OtherMinusTarget :: number

	const ClampedR = math.max(0, RendererWeight) :: number
	const ClampedA = math.max(0, AtmosphereWeight) :: number
	const WeightSum = ClampedR + ClampedA :: number
	const NormRenderer = if WeightSum > 1e-6 then ClampedR / WeightSum else 0.85 :: number
	const NormAtmo = if WeightSum > 1e-6 then ClampedA / WeightSum else 0.15 :: number

	const BaseRendererBudget = NormRenderer * AvailableManagedBudget :: number
	const BaseAtmoBudget = NormAtmo * AvailableManagedBudget :: number
	const AtmoSlack = math.max(0, BaseAtmoBudget - SafeAtmo) :: number
	const RendererSlack = math.max(0, BaseRendererBudget - SafeRenderer) :: number

	return OtherSystemsTime, OtherMinusTarget, BaseRendererBudget + AtmoSlack, BaseAtmoBudget + RendererSlack
end

--[=[
	Steps a single quality channel using asymmetric PD gains and adaptive ceiling probing.
	@param Channel ChannelState -- Mutable channel state table updated in place.
	@param AllocatedBudget number -- Allocated budget for this channel in seconds.
	@param MeasuredTime number -- Measured channel execution time in seconds.
	@param TargetFrameTime number -- Target frame duration in seconds.
	@param UpscaleOnly boolean? -- When true, skips quality drops on budget overrun.
]=]
function ControllerTheoryMath.StepChannel(
	Channel: ChannelState,
	AllocatedBudget: number,
	MeasuredTime: number,
	TargetFrameTime: number,
	UpscaleOnly: boolean?
)
	const SafeTarget = math.max(1e-5, TargetFrameTime) :: number
	const SafeMeasured = math.max(0, MeasuredTime) :: number
	const GetLoadFn = Channel.GetLoadFraction or defaultLoadFraction
	const ScoreFromLoadFn = Channel.ScoreFromLoadFraction or defaultScoreFromLoad
	const LoadFraction = GetLoadFn(Channel.RawScore) :: number
	const UnitCost = SafeMeasured / math.max(0.05, LoadFraction) :: number
	const NormalizedError = (AllocatedBudget - SafeMeasured) / SafeTarget :: number

	if
		Channel.CeilingScore < MAX_SCORE
		and Channel.CeilingUnitCost > 0
		and UnitCost <= Channel.CeilingUnitCost * CEILING_UNLOCK_RATIO
	then
		Channel.CeilingScore = MAX_SCORE
		Channel.HoldTargetFrames = BASE_HOLD_FRAMES
		Channel.ProbingCeiling = false
	end

	if NormalizedError < 0 and UpscaleOnly then
		Channel.StableFrames = 0
		Channel.PreviousError = NormalizedError
		Channel.Score = math.clamp(math.floor(Channel.RawScore + 0.5), MIN_SCORE, MAX_SCORE)
		return
	end

	if NormalizedError < 0 then
		const ErrorDrop = if NormalizedError < -ERROR_DEADBAND
			then math.min(0, NormalizedError - Channel.PreviousError)
			else 0 :: number
		const RawDown = DOWN_GAIN * NormalizedError + DERIVATIVE_GAIN * ErrorDrop :: number
		const Delta = math.clamp(RawDown, -MAX_DROP_PER_FRAME, -0.005) :: number
		const NextRaw = math.clamp(Channel.RawScore + Delta, MIN_SCORE, MAX_SCORE) :: number

		Channel.RawScore = NextRaw
		Channel.CeilingScore = math.clamp(math.min(Channel.CeilingScore, NextRaw), MIN_SCORE, MAX_SCORE)
		Channel.CeilingUnitCost = if Channel.ProbingCeiling then math.max(Channel.CeilingUnitCost, UnitCost) else UnitCost
		if Channel.ProbingCeiling then
			Channel.HoldTargetFrames = math.min(MAX_HOLD_FRAMES, Channel.HoldTargetFrames * 2)
		end
		Channel.ProbingCeiling = false
		Channel.StableFrames = 0
		Channel.PreviousError = NormalizedError
		Channel.Score = math.clamp(math.floor(Channel.RawScore + 0.5), MIN_SCORE, MAX_SCORE)
		return
	end

	Channel.StableFrames += 1
	const TargetLoadFraction = if UnitCost > 1e-6 and AllocatedBudget > 0
		then (AllocatedBudget * EQUILIBRIUM_BUDGET_RATIO) / UnitCost
		else 1.0 :: number
	const EquilibriumScore = if UnitCost > 1e-6 and AllocatedBudget > 0
		then ScoreFromLoadFn(TargetLoadFraction)
		else MAX_SCORE :: number

	if Channel.CeilingScore < MAX_SCORE and Channel.StableFrames >= Channel.HoldTargetFrames then
		Channel.CeilingScore = math.min(MAX_SCORE, Channel.CeilingScore + CEILING_PROBE_STEP)
		Channel.StableFrames = 0
		Channel.ProbingCeiling = true
	end

	const EffectiveCap = math.min(MAX_SCORE, EquilibriumScore, Channel.CeilingScore) :: number
	if NormalizedError > UPSCALE_DEADBAND and Channel.RawScore < EffectiveCap then
		const ErrorRise = math.max(0, NormalizedError - Channel.PreviousError) :: number
		const RawUp = UP_GAIN * NormalizedError + DERIVATIVE_GAIN * ErrorRise :: number
		const RiseStep = math.clamp(RawUp, 0.0005, MAX_RISE_PER_FRAME) :: number
		Channel.RawScore = math.min(EffectiveCap, Channel.RawScore + RiseStep)
	end

	Channel.PreviousError = NormalizedError
	Channel.Score = math.clamp(math.floor(Channel.RawScore + 0.5), MIN_SCORE, MAX_SCORE)
end

return ControllerTheoryMath
