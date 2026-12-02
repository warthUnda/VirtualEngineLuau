--!strict
--!native
--!optimize 2

--[=[
	@class ControllerTheory
	Public gateway for `VirtualEngine`'s closed-loop frame-budget controller
	(`RenderingRep` + `AtmosphereShadowRep`).
]=]

-- Static References --
const CoreFolder = script:WaitForChild("Core")
const ControllerFolder = script:WaitForChild("Controller")
const ControllerRepsFolder = script:WaitForChild("ControllerReps")

-- Libraries --
const ControllerTheoryMath = require(CoreFolder:WaitForChild("ControllerTheoryMath"))
const ResourceController = require(ControllerFolder:WaitForChild("ResourceController"))
const RenderingRep = require(script.Parent:WaitForChild("Render"):WaitForChild("RenderingRep"))
const AtmosphereShadowRep = require(ControllerRepsFolder:WaitForChild("AtmosphereShadowRep"))

-- Tables --
local ControllerTheory = {
	State = ResourceController.State,
	ResourceController = ResourceController,
	ControllerTheoryMath = ControllerTheoryMath,
	RenderingRep = RenderingRep,
	AtmosphereShadowRep = AtmosphereShadowRep,
	ControllerReps = {
		RenderingRep = RenderingRep,
		AtmosphereShadowRep = AtmosphereShadowRep,
	},
	Initialize = ResourceController.Initialize,
	IsEnabled = ResourceController.IsEnabled,
	SetEnabled = ResourceController.SetEnabled,
	BeginFrame = ResourceController.BeginFrame,
	EndFrame = ResourceController.EndFrame,
	StepController = ResourceController.StepController,
	UpdateWhereInFrame = ResourceController.UpdateWhereInFrame,
	SetWeights = ResourceController.SetWeights,
	ApplyConfigWeights = ResourceController.ApplyConfigWeights,
	SetTargetFps = ResourceController.SetTargetFps,
	SetTargetFrameTime = ResourceController.SetTargetFrameTime,
	SetHeadroomMs = ResourceController.SetHeadroomMs,
	SetFreeTimeReserveMs = ResourceController.SetFreeTimeReserveMs,
	GetUsableFrameTime = ResourceController.GetUsableFrameTime,
	Reset = ResourceController.Reset,
}

return ControllerTheory
