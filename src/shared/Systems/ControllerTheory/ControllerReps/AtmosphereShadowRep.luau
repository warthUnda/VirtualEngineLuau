--!strict
--!native
--!optimize 2

--[=[
	@class AtmosphereShadowRep
	Controller representative tailored to `VirtualEngine`'s planar `Shadows` and
	`SkyOcclusion` ray-disc systems, scaling shadow recompute/caster budgets and
	sun-occlusion sample counts smoothly from `1..100`.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const ControllerTheoryRoot = script.Parent.Parent

-- Libraries --
const ControllerTheoryConfig =
	require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Configs"):WaitForChild("ControllerTheoryConfig"))
const ControllerTheoryMath = require(ControllerTheoryRoot:WaitForChild("Core"):WaitForChild("ControllerTheoryMath"))
const ResourceController = require(ControllerTheoryRoot:WaitForChild("Controller"):WaitForChild("ResourceController"))

-- Configs --
const CHANNEL_NAME = "Atmosphere" :: string
const MIN_SCORE = ControllerTheoryConfig.ControllerMinScore :: number
const MAX_SCORE = ControllerTheoryConfig.ControllerMaxScore :: number
const MIN_RECOMPUTE = ControllerTheoryConfig.ControllerMinShadowRecompute :: number
const MAX_RECOMPUTE = ControllerTheoryConfig.ControllerMaxShadowRecompute :: number
const FAST_REBUILD_INTERVAL = ControllerTheoryConfig.ControllerFastShadowRebuildInterval :: number
const SLOW_REBUILD_INTERVAL = ControllerTheoryConfig.ControllerSlowShadowRebuildInterval :: number
const MIN_LOAD_FRACTION = 0.10 :: number

-- Tables --
local AtmosphereShadowRep = {}

-- Functions --
-- ============================================================================
-- 1. CHANNEL CURVES, STATE & BUDGET INTERPRETATION
-- ============================================================================

--[=[
	Converts an `Atmosphere` channel score (`1..100`) to a normalized load fraction.
	@param RawScore number -- Unclamped channel score.
	@return number -- Load fraction in `[MIN_LOAD_FRACTION, 1]`.
]=]
function AtmosphereShadowRep.GetLoadFraction(RawScore: number): number
	const Clamped = math.clamp(RawScore, MIN_SCORE, MAX_SCORE) :: number
	const Unit = (Clamped - MIN_SCORE) / (MAX_SCORE - MIN_SCORE) :: number
	return MIN_LOAD_FRACTION + (1 - MIN_LOAD_FRACTION) * Unit
end

--[=[
	Converts a normalized load fraction back into an `Atmosphere` channel score.
	@param LoadFraction number -- Normalized load fraction.
	@return number -- Corresponding score in `[MIN_SCORE, MAX_SCORE]`.
]=]
function AtmosphereShadowRep.ScoreFromLoadFraction(LoadFraction: number): number
	const ClampedLoad = math.clamp(LoadFraction, MIN_LOAD_FRACTION, 1.0) :: number
	const Unit = (ClampedLoad - MIN_LOAD_FRACTION) / (1 - MIN_LOAD_FRACTION) :: number
	return MIN_SCORE + (MAX_SCORE - MIN_SCORE) * Unit
end

--[=[
	Returns the active `Atmosphere` channel score (`100` when the controller is disabled).
	@return number -- Active channel score.
]=]
function AtmosphereShadowRep.GetScore(): number
	return ResourceController.GetChannelScore(CHANNEL_NAME)
end

--[=[
	Returns the configured budget weight for the `Atmosphere` channel.
	@return number -- Channel weight.
]=]
function AtmosphereShadowRep.GetWeight(): number
	return ResourceController.State.Weights.Atmosphere
end

--[=[
	Reports measured `Atmosphere` subsystem CPU time (seconds) to `ResourceController`.
	@param ElapsedSeconds number -- Frame duration spent in atmosphere/shadow work.
]=]
function AtmosphereShadowRep.ReportFeedback(ElapsedSeconds: number)
	ResourceController.ReportChannelFeedback(CHANNEL_NAME, ElapsedSeconds)
end

--[=[
	Maps quality score `1..100` to `(MaxShadowRecompute, CasterRebuildInterval, SkyOcclusionSamples)`.
	@param ScoreOverride number? -- Optional score override in place of the live channel score.
	@return (number, number, number) -- `(MaxRecompute, RebuildInterval, SkySamples)`.
]=]
function AtmosphereShadowRep.Interpret(ScoreOverride: number?): (number, number, number)
	const TargetScore = if ScoreOverride ~= nil then ScoreOverride else AtmosphereShadowRep.GetScore() :: number
	const ClampedScore = ControllerTheoryMath.ClampScore(TargetScore) :: number
	const Unit = (ClampedScore - MIN_SCORE) / (MAX_SCORE - MIN_SCORE) :: number

	const MaxRecompute = math.clamp(
		math.floor(MIN_RECOMPUTE + (MAX_RECOMPUTE - MIN_RECOMPUTE) * Unit + 0.5),
		MIN_RECOMPUTE,
		MAX_RECOMPUTE
	) :: number
	const RebuildInterval = math.clamp(
		math.floor(SLOW_REBUILD_INTERVAL - (SLOW_REBUILD_INTERVAL - FAST_REBUILD_INTERVAL) * Unit + 0.5),
		FAST_REBUILD_INTERVAL,
		SLOW_REBUILD_INTERVAL
	) :: number
	const SkySamples = if ClampedScore >= 75 then 17 elseif ClampedScore >= 35 then 9 else 1 :: number

	return MaxRecompute, RebuildInterval, SkySamples
end

--[=[
	Applies interpreted quality budgets onto `Shadows` and `SkyOcclusion` modules.
	@param ShadowsModule any? -- Optional `Shadows` module exposing `SetQualityBudget`.
	@param SkyOcclusionModule any? -- Optional `SkyOcclusion` module exposing `SetSampleCount`.
	@param ScoreOverride number? -- Optional score override in place of the live channel score.
]=]
function AtmosphereShadowRep.ApplyBudgets(ShadowsModule: any?, SkyOcclusionModule: any?, ScoreOverride: number?)
	const MaxRecompute: number, RebuildInterval: number, SkySamples: number =
		AtmosphereShadowRep.Interpret(ScoreOverride)
	if ShadowsModule ~= nil and type(ShadowsModule.SetQualityBudget) == "function" then
		ShadowsModule.SetQualityBudget(MaxRecompute, RebuildInterval)
	end
	if SkyOcclusionModule ~= nil and type(SkyOcclusionModule.SetSampleCount) == "function" then
		SkyOcclusionModule.SetSampleCount(SkySamples)
	end
end

ResourceController.BindChannelCurves(
	CHANNEL_NAME,
	AtmosphereShadowRep.GetLoadFraction,
	AtmosphereShadowRep.ScoreFromLoadFraction
)

return AtmosphereShadowRep
