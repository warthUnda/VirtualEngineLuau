--!strict
--!native
--!optimize 2

--[=[
	@class ControllerTheoryFacade
	Gameplay-facing facade over `Shared.Systems.ControllerTheory` for closed-loop
	frame-budget control, channel scores, resolution scaling, and atmosphere budgets.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const SystemsFolder = SharedFolder:WaitForChild("Systems")

-- Libraries --
const ControllerTheoryConfig = require(SharedFolder:WaitForChild("Configs"):WaitForChild("ControllerTheoryConfig"))
const ControllerTheorySystem = require(SystemsFolder:WaitForChild("ControllerTheory"))
const ResourceController = ControllerTheorySystem.ResourceController
const RenderingRep = ControllerTheorySystem.RenderingRep
const AtmosphereShadowRep = ControllerTheorySystem.AtmosphereShadowRep

-- Configs --
export type ControllerSingletonState = typeof(ControllerTheorySystem.State)

-- Variables --
local LastAppliedTargetFps = ControllerTheoryConfig.ControllerTargetFPS :: number
local LastAppliedTargetFrameTime = ControllerTheoryConfig.ControllerTargetFrameTime :: number
local LastAppliedHeadroomMs = ControllerTheoryConfig.ControllerHeadroomMs :: number
local LastAppliedReserveMs = ControllerTheoryConfig.ControllerFreeTimeReserve :: number

-- Tables --
-- the config table is the facade: assign its variables from a script, then call Apply()
local ControllerTheory = ControllerTheoryConfig

-- Functions --

-- ============================================================================
-- 1. FRAME LIFECYCLE & BUDGET CONTROL
-- ============================================================================

--[=[
	Initializes the closed-loop frame budget controller.
]=]
function ControllerTheory.Initialize()
	ControllerTheorySystem.Initialize()
end

--[=[
	Marks the start of a frame and optionally steps the previous frame delta.

	@param TotalFrameDeltaTime number? -- Optional elapsed frame delta time.
]=]
function ControllerTheory.BeginFrame(TotalFrameDeltaTime: number?)
	ControllerTheorySystem.BeginFrame(TotalFrameDeltaTime)
end

--[=[
	Completes the current frame and updates quality budgets from measured channel timings.

	@param SchedulerDeltaTime number -- Frame scheduler delta time in seconds.
]=]
function ControllerTheory.EndFrame(SchedulerDeltaTime: number)
	ControllerTheorySystem.EndFrame(SchedulerDeltaTime)
end

--[=[
	Steps the controller directly using `TotalFrameDeltaTime`.

	@param TotalFrameDeltaTime number -- Total frame duration in seconds.
]=]
function ControllerTheory.StepController(TotalFrameDeltaTime: number)
	ControllerTheorySystem.StepController(TotalFrameDeltaTime)
end

--[=[
	Resets controller weights, channel scores, budgets, and frame counters to defaults.
]=]
function ControllerTheory.Reset()
	ControllerTheorySystem.Reset()
end

--[=[
	Returns whether adaptive budget scaling is currently enabled.

	@return boolean -- True when enabled.
]=]
function ControllerTheory.IsEnabled(): boolean
	return ControllerTheorySystem.IsEnabled()
end

--[=[
	Enables or disables adaptive budget scaling.

	@param Enabled boolean -- Desired enabled state.
]=]
function ControllerTheory.SetEnabled(Enabled: boolean)
	ControllerTheorySystem.SetEnabled(Enabled)
end

--[=[
	Updates normalized budget weights between the `Renderer` and `Atmosphere` channels.

	@param RendererWeight number -- Relative renderer weight.
	@param AtmosphereWeight number -- Relative atmosphere/shadow weight.
]=]
function ControllerTheory.SetWeights(RendererWeight: number, AtmosphereWeight: number)
	ControllerTheorySystem.SetWeights(RendererWeight, AtmosphereWeight)
end

--[=[
	Returns the live controller singleton state table.

	@return ControllerSingletonState -- Shared controller state.
]=]
function ControllerTheory.GetState(): ControllerSingletonState
	return ResourceController.State
end

-- ============================================================================
-- 2. CHANNEL SCORES, SCALING & FEEDBACK
-- ============================================================================

--[=[
	Returns the current `Renderer` quality score (`1..100`).

	@return number -- Renderer quality score.
]=]
function ControllerTheory.GetRendererScore(): number
	return RenderingRep.GetScore()
end

--[=[
	Translates a renderer score (or current score) into a linear resolution scale `[min, 1]`.

	@param ScoreOverride number? -- Optional score override in `1..100`.
	@return number -- Linear resolution scale factor.
]=]
function ControllerTheory.GetResolutionScale(ScoreOverride: number?): number
	return RenderingRep.GetResolutionScale(ScoreOverride)
end

--[=[
	Quantizes `(BaseWidth, BaseHeight)` into `(ScaledWidth, ScaledHeight, LinearScale)`.

	@param BaseWidth number -- Base render width in pixels.
	@param BaseHeight number -- Base render height in pixels.
	@param ScoreOverride number? -- Optional score override in `1..100`.
	@return (number, number, number) -- `(ScaledWidth, ScaledHeight, LinearScale)`.
]=]
function ControllerTheory.InterpretResolution(
	BaseWidth: number,
	BaseHeight: number,
	ScoreOverride: number?
): (number, number, number)
	return RenderingRep.Interpret(BaseWidth, BaseHeight, ScoreOverride)
end

--[=[
	Reports measured renderer CPU work for the current frame.

	@param ElapsedSeconds number -- Measured renderer duration in seconds.
]=]
function ControllerTheory.ReportRendererFeedback(ElapsedSeconds: number)
	RenderingRep.ReportFeedback(ElapsedSeconds)
end

--[=[
	Returns whether adaptive worker-entity projection/chunking budgeting is enabled.

	@return boolean -- True when enabled.
]=]
function ControllerTheory.IsWorkerEntitiesEnabled(): boolean
	return RenderingRep.IsWorkerEntitiesEnabled()
end

--[=[
	Toggles adaptive worker-entity projection/chunking budgeting on `RenderingRep`.

	@param Enabled boolean -- Desired enabled state.
]=]
function ControllerTheory.SetWorkerEntitiesEnabled(Enabled: boolean)
	RenderingRep.SetWorkerEntitiesEnabled(Enabled)
end

--[=[
	Maps renderer score `1..100` to `(MaxEntitiesPerWorker, SubPixelCullPixels, StageFarClip)`.

	@param ScoreOverride number? -- Optional score override in `1..100`.
	@return (number, number, number) -- `(MaxEntitiesPerWorker, SubPixelCullPixels, StageFarClip)`.
]=]
function ControllerTheory.InterpretWorkerEntities(ScoreOverride: number?): (number, number, number)
	return RenderingRep.InterpretWorkerEntities(ScoreOverride)
end

--[=[
	Returns the current `Atmosphere` quality score (`1..100`).

	@return number -- Atmosphere quality score.
]=]
function ControllerTheory.GetAtmosphereScore(): number
	return AtmosphereShadowRep.GetScore()
end

--[=[
	Maps an atmosphere score into `(MaxShadowRecompute, CasterRebuildInterval, SkyOcclusionSamples)`.

	@param ScoreOverride number? -- Optional score override in `1..100`.
	@return (number, number, number) -- `(MaxRecompute, RebuildInterval, SkySamples)`.
]=]
function ControllerTheory.InterpretAtmosphere(ScoreOverride: number?): (number, number, number)
	return AtmosphereShadowRep.Interpret(ScoreOverride)
end

--[=[
	Applies atmosphere quality budgets onto `Shadows` and `SkyOcclusion` modules.

	@param ShadowsModule any? -- Optional `Shadows` module.
	@param SkyOcclusionModule any? -- Optional `SkyOcclusion` module.
	@param ScoreOverride number? -- Optional score override in `1..100`.
]=]
function ControllerTheory.ApplyAtmosphereBudgets(ShadowsModule: any?, SkyOcclusionModule: any?, ScoreOverride: number?)
	AtmosphereShadowRep.ApplyBudgets(ShadowsModule, SkyOcclusionModule, ScoreOverride)
end

--[=[
	Reports measured atmosphere/shadow CPU work for the current frame.

	@param ElapsedSeconds number -- Measured atmosphere duration in seconds.
]=]
function ControllerTheory.ReportAtmosphereFeedback(ElapsedSeconds: number)
	AtmosphereShadowRep.ReportFeedback(ElapsedSeconds)
end

--[=[
	Updates target frame rate in FPS (`TargetFrameTime = 1 / TargetFps`).

	@param TargetFps number -- Target frame rate in frames per second.
]=]
function ControllerTheory.SetTargetFps(TargetFps: number)
	ControllerTheorySystem.SetTargetFps(TargetFps)
end

--[=[
	Updates target frame time in seconds.

	@param TargetFrameTimeSeconds number -- Target frame time in seconds.
]=]
function ControllerTheory.SetTargetFrameTime(TargetFrameTimeSeconds: number)
	ControllerTheorySystem.SetTargetFrameTime(TargetFrameTimeSeconds)
end

--[=[
	Updates headroom in milliseconds (`UsableFrameTime = TargetFrameTime - Headroom`).

	@param HeadroomMilliseconds number -- Headroom in milliseconds.
]=]
function ControllerTheory.SetHeadroomMs(HeadroomMilliseconds: number)
	ControllerTheorySystem.SetHeadroomMs(HeadroomMilliseconds)
end

--[=[
	Returns the current usable managed frame budget in seconds (`TargetFrameTime - Headroom`).

	@return number -- Usable frame time in seconds.
]=]
function ControllerTheory.GetUsableFrameTime(): number
	return ControllerTheorySystem.GetUsableFrameTime()
end

--[=[
	Pushes the current `ControllerEnabled`, `ControllerTargetFPS` / `ControllerTargetFrameTime`,
	`ControllerHeadroomMs` / `ControllerFreeTimeReserve` (ms), `ControllerRendererWeight`,
	`ControllerAtmosphereWeight`, and `ControllerWorkerEntitiesEnabled` values into the running controller.
]=]
function ControllerTheory.Apply()
	ControllerTheorySystem.SetEnabled(ControllerTheoryConfig.ControllerEnabled)

	if ControllerTheoryConfig.ControllerTargetFPS ~= LastAppliedTargetFps then
		const NextFps = math.max(1, ControllerTheoryConfig.ControllerTargetFPS :: number) :: number
		ControllerTheoryConfig.ControllerTargetFrameTime = 1 / NextFps
		ControllerTheorySystem.SetTargetFps(NextFps)
	elseif ControllerTheoryConfig.ControllerTargetFrameTime ~= LastAppliedTargetFrameTime then
		const NextFrameTime = math.max(1e-4, ControllerTheoryConfig.ControllerTargetFrameTime :: number) :: number
		ControllerTheoryConfig.ControllerTargetFPS = 1 / NextFrameTime
		ControllerTheorySystem.SetTargetFrameTime(NextFrameTime)
	else
		ControllerTheorySystem.SetTargetFps(ControllerTheoryConfig.ControllerTargetFPS)
	end
	LastAppliedTargetFps = ControllerTheoryConfig.ControllerTargetFPS
	LastAppliedTargetFrameTime = ControllerTheoryConfig.ControllerTargetFrameTime

	local NextHeadroomMs = ControllerTheoryConfig.ControllerHeadroomMs :: number
	if ControllerTheoryConfig.ControllerHeadroomMs ~= LastAppliedHeadroomMs then
		ControllerTheoryConfig.ControllerFreeTimeReserve = NextHeadroomMs
	elseif ControllerTheoryConfig.ControllerFreeTimeReserve ~= LastAppliedReserveMs then
		NextHeadroomMs = ControllerTheoryConfig.ControllerFreeTimeReserve
		ControllerTheoryConfig.ControllerHeadroomMs = NextHeadroomMs
	end
	LastAppliedHeadroomMs = NextHeadroomMs
	LastAppliedReserveMs = NextHeadroomMs
	ControllerTheorySystem.SetHeadroomMs(NextHeadroomMs)

	ControllerTheorySystem.ApplyConfigWeights()
	RenderingRep.SetWorkerEntitiesEnabled(ControllerTheoryConfig.ControllerWorkerEntitiesEnabled)
end
return ControllerTheory
