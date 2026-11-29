--!strict
--!native
--!optimize 2

--[=[
	@class ControllerTheorySpec
	TestEZ specification for `ControllerTheoryMath`, `ResourceController`,
	`RenderingRep`, and `AtmosphereShadowRep` (`VirtualEngine` tailored representatives).
]=]

const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const SystemsFolder = SharedFolder:WaitForChild("Systems")
const ControllerTheory = require(SystemsFolder:WaitForChild("ControllerTheory"))
const ControllerTheoryMath = ControllerTheory.ControllerTheoryMath
const ResourceController = ControllerTheory.ResourceController
const RenderingRep = ControllerTheory.RenderingRep
const AtmosphereShadowRep = ControllerTheory.AtmosphereShadowRep
const Shadows = require(SystemsFolder:WaitForChild("Render"):WaitForChild("Controller"):WaitForChild("Shadows"))

return function()
	describe("ControllerTheoryMath", function()
		it("clamps NaN and out-of-range scores safely", function()
			expect(ControllerTheoryMath.ClampScore(0 / 0)).to.equal(100)
			expect(ControllerTheoryMath.ClampScore(-25)).to.equal(1)
			expect(ControllerTheoryMath.ClampScore(250)).to.equal(100)
			expect(ControllerTheoryMath.ClampScore(74.6)).to.equal(75)
		end)

		it("allocates usable frame budget and shares slack across Renderer and Atmosphere", function()
			const TargetDt = 1 / 60
			const Reserve = 0.004
			const OtherTime, OtherMinusTarget, RendBudget, AtmoBudget = ControllerTheoryMath.ComputeBudgetAllocation(
				0.010,
				0.0005,
				0.006,
				0.010,
				TargetDt,
				0.85,
				0.15,
				Reserve
			)
			expect(OtherTime > 0.003).to.equal(true)
			expect(OtherMinusTarget < 0).to.equal(true)
			expect(RendBudget > AtmoBudget).to.equal(true)
		end)

		it("steps channels down on overrun and probes/unlocks ceiling when cost drops", function()
			const Channel: ControllerTheoryMath.ChannelState = {
				RawScore = 100,
				Score = 100,
				PreviousError = 0,
				CeilingScore = 100,
				CeilingUnitCost = 0,
				StableFrames = 0,
				HoldTargetFrames = 3,
				ProbingCeiling = false,
				GetLoadFraction = nil,
				ScoreFromLoadFraction = nil,
			}

			for _ = 1, 8 do
				ControllerTheoryMath.StepChannel(Channel, 0.004, 0.012, 1 / 60)
			end
			expect(Channel.RawScore < 100).to.equal(true)
			expect(Channel.CeilingScore <= Channel.RawScore).to.equal(true)
			const LockedCeiling = Channel.CeilingScore

			for _ = 1, 4 do
				ControllerTheoryMath.StepChannel(Channel, 0.010, 0.006, 1 / 60)
			end
			expect(Channel.CeilingScore > LockedCeiling).to.equal(true)

			ControllerTheoryMath.StepChannel(Channel, 0.010, 0.001, 1 / 60)
			expect(Channel.CeilingScore).to.equal(100)
		end)
	end)

	describe("ResourceController & VirtualEngine Representatives", function()
		beforeEach(function()
			ResourceController.Reset()
			ResourceController.SetEnabled(true)
		end)

		it("normalizes weights and locks scores to 100 when disabled", function()
			ResourceController.SetWeights(3, 1)
			expect(math.abs(ResourceController.State.Weights.Renderer - 0.75) < 1e-4).to.equal(true)
			expect(math.abs(ResourceController.State.Weights.Atmosphere - 0.25) < 1e-4).to.equal(true)

			ResourceController.SetWeights(0 / 0, 5)
			expect(math.abs(ResourceController.State.Weights.Renderer - 0.75) < 1e-4).to.equal(true)

			ResourceController.SetChannelScore("Renderer", 50)
			ResourceController.SetChannelScore("Atmosphere", 40)
			expect(RenderingRep.GetScore()).to.equal(50)
			expect(AtmosphereShadowRep.GetScore()).to.equal(40)

			ResourceController.SetEnabled(false)
			expect(RenderingRep.GetScore()).to.equal(100)
			expect(AtmosphereShadowRep.GetScore()).to.equal(100)
		end)

		it("scales resolution via RenderingRep while preserving viewport floor and aspect", function()
			const FullW, FullH, FullScale = RenderingRep.Interpret(640, 360, 100)
			expect(FullW).to.equal(640)
			expect(FullH).to.equal(360)
			expect(FullScale).to.equal(1)

			const LowW, LowH, LowScale = RenderingRep.Interpret(640, 360, 25)
			expect(LowW >= 32 and LowW < 640).to.equal(true)
			expect(LowH >= 32 and LowH < 360).to.equal(true)
			expect(LowScale < 1 and LowScale > 0.2).to.equal(true)
			expect(LowW % 4).to.equal(0)
			expect(LowH % 4).to.equal(0)
		end)

		it("scales VirtualEngine Shadows and SkyOcclusion budgets via AtmosphereShadowRep", function()
			const MaxRecompHi, RebuildHi, SamplesHi = AtmosphereShadowRep.Interpret(100)
			expect(MaxRecompHi).to.equal(24)
			expect(RebuildHi).to.equal(8)
			expect(SamplesHi).to.equal(9)

			const MaxRecompMid, RebuildMid, SamplesMid = AtmosphereShadowRep.Interpret(50)
			expect(MaxRecompMid < 24 and MaxRecompMid > 2).to.equal(true)
			expect(RebuildMid > 8 and RebuildMid < 24).to.equal(true)
			expect(SamplesMid).to.equal(5)

			const MaxRecompLo, RebuildLo, SamplesLo = AtmosphereShadowRep.Interpret(5)
			expect(MaxRecompLo <= 4).to.equal(true)
			expect(RebuildLo >= 22).to.equal(true)
			expect(SamplesLo).to.equal(1)

			AtmosphereShadowRep.ApplyBudgets(Shadows, nil, 10)
			const AppliedRecompute, AppliedInterval = Shadows.GetQualityBudget()
			expect(AppliedRecompute <= 6).to.equal(true)
			expect(AppliedInterval >= 20).to.equal(true)

			AtmosphereShadowRep.ApplyBudgets(Shadows, nil, 100)
			const RestoredRecompute, RestoredInterval = Shadows.GetQualityBudget()
			expect(RestoredRecompute).to.equal(24)
			expect(RestoredInterval).to.equal(8)
		end)
	end)
end
