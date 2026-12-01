--!strict
--!native
--!optimize 2

--[=[
	@class ControllerTheory
	Public gateway for `VirtualEngine`'s closed-loop frame-budget controller
	(`RenderingRep` + `AtmosphereShadowRep`).
]=]

const CoreFolder = script:WaitForChild("Core")
const ControllerFolder = script:WaitForChild("Controller")
const ControllerRepsFolder = script:WaitForChild("ControllerReps")

const ControllerTheoryMath = require(CoreFolder:WaitForChild("ControllerTheoryMath"))
const ResourceController = require(ControllerFolder:WaitForChild("ResourceController"))
const RenderingRep = require(script.Parent:WaitForChild("Render"):WaitForChild("RenderingRep"))
const AtmosphereShadowRep = require(ControllerRepsFolder:WaitForChild("AtmosphereShadowRep"))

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
	SetFreeTimeReserveMs = ResourceController.SetFreeTimeReserveMs,
	Reset = ResourceController.Reset,
}

return ControllerTheory
