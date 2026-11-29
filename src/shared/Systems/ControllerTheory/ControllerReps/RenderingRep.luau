--!strict
--!native
--!optimize 2

--[=[
	@class RenderingRep
	Controller representative mapping `Renderer` quality score `1..100` onto
	aspect-preserving resolution scale for `VirtualEngine`'s software rasterizer.
]=]

const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

const ControllerTheoryRoot = script.Parent.Parent
const ControllerTheoryConfig =
	require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Configs"):WaitForChild("ControllerTheoryConfig"))
const ControllerTheoryMath = require(ControllerTheoryRoot:WaitForChild("Core"):WaitForChild("ControllerTheoryMath"))
const ResourceController = require(ControllerTheoryRoot:WaitForChild("Controller"):WaitForChild("ResourceController"))

const CHANNEL_NAME = "Renderer" :: string
const MIN_SCORE = ControllerTheoryConfig.ControllerMinScore :: number
const MAX_SCORE = ControllerTheoryConfig.ControllerMaxScore :: number
const MIN_RES_SCALE = ControllerTheoryConfig.ControllerMinResolutionScale :: number
const MIN_AREA_FRACTION = MIN_RES_SCALE * MIN_RES_SCALE :: number
const RES_STEP = math.max(1, ControllerTheoryConfig.ControllerResolutionStep :: number) :: number
const MIN_VIEWPORT_DIM = ControllerTheoryConfig.ControllerMinViewportDim :: number

local LastFrameElapsedSeconds = 0 :: number

local RenderingRep = {}

function RenderingRep.GetLoadFraction(RawScore: number): number
	const Clamped = math.clamp(RawScore, MIN_SCORE, MAX_SCORE) :: number
	const Unit = (Clamped - MIN_SCORE) / (MAX_SCORE - MIN_SCORE) :: number
	return MIN_AREA_FRACTION + (1 - MIN_AREA_FRACTION) * Unit
end

function RenderingRep.ScoreFromLoadFraction(LoadFraction: number): number
	const ClampedArea = math.clamp(LoadFraction, MIN_AREA_FRACTION, 1.0) :: number
	const Unit = (ClampedArea - MIN_AREA_FRACTION) / (1 - MIN_AREA_FRACTION) :: number
	return MIN_SCORE + (MAX_SCORE - MIN_SCORE) * Unit
end

function RenderingRep.GetScore(): number
	return ResourceController.GetChannelScore(CHANNEL_NAME)
end

function RenderingRep.GetWeight(): number
	return ResourceController.State.Weights.Renderer
end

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

function RenderingRep.ReportFeedback(ElapsedSeconds: number)
	LastFrameElapsedSeconds = math.max(0, ElapsedSeconds)
	ResourceController.ReportChannelFeedback(CHANNEL_NAME, LastFrameElapsedSeconds)
end

function RenderingRep.GetLastFrameElapsed(): number
	return LastFrameElapsedSeconds
end

--[=[
	Translates a `1..100` score into quantized `(ScaledWidth, ScaledHeight, LinearScale)`
	preserving aspect ratio and enforcing `ControllerMinViewportDim`.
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

ResourceController.BindChannelCurves(CHANNEL_NAME, RenderingRep.GetLoadFraction, RenderingRep.ScoreFromLoadFraction)

return RenderingRep
