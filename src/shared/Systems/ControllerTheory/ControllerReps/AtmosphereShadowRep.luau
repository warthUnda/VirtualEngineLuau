--!strict
--!native
--!optimize 2

--[=[
	@class AtmosphereShadowRep
	Controller representative tailored to `VirtualEngine`'s planar `Shadows` and
	`SkyOcclusion` ray-disc systems, scaling shadow recompute/caster budgets and
	sun-occlusion sample counts smoothly from `1..100`.
]=]

const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

const ControllerTheoryRoot = script.Parent.Parent
const ControllerTheoryConfig =
	require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Configs"):WaitForChild("ControllerTheoryConfig"))
const ControllerTheoryMath = require(ControllerTheoryRoot:WaitForChild("Core"):WaitForChild("ControllerTheoryMath"))
const ResourceController = require(ControllerTheoryRoot:WaitForChild("Controller"):WaitForChild("ResourceController"))

const CHANNEL_NAME = "Atmosphere" :: string
const MIN_SCORE = ControllerTheoryConfig.ControllerMinScore :: number
const MAX_SCORE = ControllerTheoryConfig.ControllerMaxScore :: number
const MIN_RECOMPUTE = ControllerTheoryConfig.ControllerMinShadowRecompute :: number
const MAX_RECOMPUTE = ControllerTheoryConfig.ControllerMaxShadowRecompute :: number
const FAST_REBUILD_INTERVAL = ControllerTheoryConfig.ControllerFastShadowRebuildInterval :: number
const SLOW_REBUILD_INTERVAL = ControllerTheoryConfig.ControllerSlowShadowRebuildInterval :: number
const MIN_LOAD_FRACTION = 0.10 :: number

local AtmosphereShadowRep = {}

function AtmosphereShadowRep.GetLoadFraction(RawScore: number): number
	const Clamped = math.clamp(RawScore, MIN_SCORE, MAX_SCORE) :: number
	const Unit = (Clamped - MIN_SCORE) / (MAX_SCORE - MIN_SCORE) :: number
	return MIN_LOAD_FRACTION + (1 - MIN_LOAD_FRACTION) * Unit
end

function AtmosphereShadowRep.ScoreFromLoadFraction(LoadFraction: number): number
	const ClampedLoad = math.clamp(LoadFraction, MIN_LOAD_FRACTION, 1.0) :: number
	const Unit = (ClampedLoad - MIN_LOAD_FRACTION) / (1 - MIN_LOAD_FRACTION) :: number
	return MIN_SCORE + (MAX_SCORE - MIN_SCORE) * Unit
end

function AtmosphereShadowRep.GetScore(): number
	return ResourceController.GetChannelScore(CHANNEL_NAME)
end

function AtmosphereShadowRep.GetWeight(): number
	return ResourceController.State.Weights.Atmosphere
end

function AtmosphereShadowRep.ReportFeedback(ElapsedSeconds: number)
	ResourceController.ReportChannelFeedback(CHANNEL_NAME, ElapsedSeconds)
end

--[=[
	Maps quality score `1..100` to `(MaxShadowRecompute, CasterRebuildInterval, SkyOcclusionSamples)`.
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
	const SkySamples = if ClampedScore >= 75 then 9 elseif ClampedScore >= 35 then 5 else 1 :: number

	return MaxRecompute, RebuildInterval, SkySamples
end

--[=[
	Applies interpreted quality budgets onto `Shadows` and `SkyOcclusion` modules.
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
