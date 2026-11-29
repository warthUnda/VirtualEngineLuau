--!strict
--!native
--!optimize 2

--[=[
	@class ControllerTheoryConfig
	Closed-loop adaptive frame-budget controller tuning constants tailored to
	`VirtualEngine`'s parallel software renderer and atmosphere/shadow pipeline.
]=]

local ControllerTheoryConfig = {}

ControllerTheoryConfig.ControllerEnabled = true :: boolean
ControllerTheoryConfig.ControllerTargetFPS = 60 :: number
ControllerTheoryConfig.ControllerTargetFrameTime = (1 / ControllerTheoryConfig.ControllerTargetFPS) :: number
ControllerTheoryConfig.ControllerFreeTimeReserve = 0.005 :: number

ControllerTheoryConfig.ControllerRendererWeight = 0.85 :: number
ControllerTheoryConfig.ControllerAtmosphereWeight = 0.15 :: number

ControllerTheoryConfig.ControllerMinScore = 1 :: number
ControllerTheoryConfig.ControllerMaxScore = 100 :: number
ControllerTheoryConfig.ControllerInitialScore = 100 :: number

ControllerTheoryConfig.ControllerDownGain = 1.25 :: number
ControllerTheoryConfig.ControllerUpGain = 0.00000003 :: number
ControllerTheoryConfig.ControllerDerivativeGain = 0.25 :: number
ControllerTheoryConfig.ControllerErrorDeadband = 0.02 :: number
ControllerTheoryConfig.ControllerMaxDropPerFrame = 0.25 :: number
ControllerTheoryConfig.ControllerMaxRisePerFrame = 0.0055 :: number
ControllerTheoryConfig.ControllerEquilibriumBudgetRatio = 0.82 :: number
ControllerTheoryConfig.ControllerUpscaleHeadroomDeadband = 0.04 :: number
ControllerTheoryConfig.ControllerBaseCeilingHoldFrames = 10 :: number
ControllerTheoryConfig.ControllerMaxCeilingHoldFrames = 180 :: number
ControllerTheoryConfig.ControllerCeilingProbeStep = 4.0 :: number
ControllerTheoryConfig.ControllerCeilingUnlockRatio = 0.70 :: number

ControllerTheoryConfig.ControllerMinResolutionScale = 0.25 :: number
ControllerTheoryConfig.ControllerResolutionStep = 4 :: number
ControllerTheoryConfig.ControllerMinViewportDim = 32 :: number

ControllerTheoryConfig.ControllerMinShadowRecompute = 2 :: number
ControllerTheoryConfig.ControllerMaxShadowRecompute = 24 :: number
ControllerTheoryConfig.ControllerFastShadowRebuildInterval = 8 :: number
ControllerTheoryConfig.ControllerSlowShadowRebuildInterval = 24 :: number

return ControllerTheoryConfig
