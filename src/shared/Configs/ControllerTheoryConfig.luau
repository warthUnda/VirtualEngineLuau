--!strict
--!native
--!optimize 2

--[=[
	@class ControllerTheoryConfig
	Closed-loop adaptive frame-budget controller tuning constants tailored to
	`VirtualEngine`'s parallel software renderer and atmosphere/shadow pipeline.
]=]

-- Tables --
local ControllerTheoryConfig = {}

ControllerTheoryConfig.ControllerEnabled = true :: boolean
ControllerTheoryConfig.ControllerTargetFPS = 40 :: number
-- Target frame time in seconds derived from ControllerTargetFPS (1 / 40 = 0.025 s).
ControllerTheoryConfig.ControllerTargetFrameTime = (1 / ControllerTheoryConfig.ControllerTargetFPS) :: number
-- Headroom (in milliseconds) subtracted from target frame time to form usable managed budget, e.g. 2 = 2 ms.
ControllerTheoryConfig.ControllerHeadroomMs = 2 :: number
-- Backward-compatible alias for ControllerHeadroomMs (milliseconds).
ControllerTheoryConfig.ControllerFreeTimeReserve = ControllerTheoryConfig.ControllerHeadroomMs :: number

ControllerTheoryConfig.ControllerRendererWeight = 0.85 :: number
ControllerTheoryConfig.ControllerAtmosphereWeight = 0.15 :: number

ControllerTheoryConfig.ControllerMinScore = 1 :: number
ControllerTheoryConfig.ControllerMaxScore = 100 :: number
ControllerTheoryConfig.ControllerInitialScore = 100 :: number

ControllerTheoryConfig.ControllerDownGain = 1.25 :: number
ControllerTheoryConfig.ControllerUpGain = 0.35 :: number
ControllerTheoryConfig.ControllerDerivativeGain = 0.25 :: number
ControllerTheoryConfig.ControllerErrorDeadband = 0.02 :: number
ControllerTheoryConfig.ControllerMaxDropPerFrame = 0.25 :: number
ControllerTheoryConfig.ControllerMaxRisePerFrame = 0.18 :: number
ControllerTheoryConfig.ControllerEquilibriumBudgetRatio = 0.96 :: number
ControllerTheoryConfig.ControllerUpscaleHeadroomDeadband = 0.02 :: number
ControllerTheoryConfig.ControllerBaseCeilingHoldFrames = 10 :: number
ControllerTheoryConfig.ControllerMaxCeilingHoldFrames = 180 :: number
ControllerTheoryConfig.ControllerCeilingProbeStep = 4.0 :: number
ControllerTheoryConfig.ControllerCeilingUnlockRatio = 0.70 :: number

ControllerTheoryConfig.ControllerMinResolutionScale = 0.25 :: number
ControllerTheoryConfig.ControllerResolutionStep = 4 :: number
ControllerTheoryConfig.ControllerMinViewportDim = 32 :: number

ControllerTheoryConfig.ControllerWorkerEntitiesEnabled = true :: boolean
ControllerTheoryConfig.ControllerMinWorkerEntities = 96 :: number
ControllerTheoryConfig.ControllerMaxWorkerEntities = 1024 :: number
ControllerTheoryConfig.ControllerMinSubPixelCull = 0.25 :: number
ControllerTheoryConfig.ControllerMaxSubPixelCull = 1.75 :: number
ControllerTheoryConfig.ControllerMinStageFarClip = 120 :: number

ControllerTheoryConfig.ControllerMinShadowRecompute = 4 :: number
ControllerTheoryConfig.ControllerMaxShadowRecompute = 96 :: number
ControllerTheoryConfig.ControllerFastShadowRebuildInterval = 1 :: number
ControllerTheoryConfig.ControllerSlowShadowRebuildInterval = 12 :: number

return ControllerTheoryConfig
