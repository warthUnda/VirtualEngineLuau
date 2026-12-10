--!strict
--!optimize 2

--[=[
	@class ControllerTheorySpec
	TestEZ specification for `ControllerTheoryMath`, `ResourceController`,
	`RenderingRep`, and `AtmosphereShadowRep` (`VirtualEngine` tailored representatives).
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const SystemsFolder = SharedFolder:WaitForChild("Systems")

-- Libraries --
const ControllerTheory = require(SystemsFolder:WaitForChild("ControllerTheory"))
const ControllerTheoryMath = ControllerTheory.ControllerTheoryMath
const ResourceController = ControllerTheory.ResourceController
const RenderingRep = ControllerTheory.RenderingRep
const AtmosphereShadowRep = ControllerTheory.AtmosphereShadowRep

-- Functions --
return function()
	describe("ControllerTheoryMath", function()
		it("clamps NaN and out-of-range scores safely", function()
			expect(ControllerTheoryMath.ClampScore(0 / 0)).to.equal(100)
			expect(ControllerTheoryMath.ClampScore(-25)).to.equal(1)
			expect(ControllerTheoryMath.ClampScore(250)).to.equal(100)
			expect(ControllerTheoryMath.ClampScore(74.6)).to.equal(75)
		end)

		it("computes usable frame time as TargetFrameTime minus Headroom and subtracts OtherSystemsTime", function()
			const TargetDt = 1 / 40
			const Headroom = 0.005
			expect(ControllerTheoryMath.ComputeUsableFrameTime(TargetDt, Headroom)).to.be.near(0.020, 1e-9)
			expect(ControllerTheoryMath.ComputeUsableFrameTime(TargetDt, 0.050)).to.be.near(1e-4, 1e-9)

			const OtherTime, OtherMinusTarget, RendBudget, AtmoBudget = ControllerTheoryMath.ComputeBudgetAllocation(
				0.015,
				0.001,
				0.010,
				0.015,
				TargetDt,
				0.85,
				0.15,
				Headroom
			)
			-- OtherSystemsTime = 0.015 - 0.011 = 0.004; Usable = 0.020; Available = 0.020 - 0.004 = 0.016
			expect(OtherTime).to.be.near(0.004, 1e-6)
			expect(OtherMinusTarget).to.be.near(-0.016, 1e-6)
			const BaseAtmo = 0.15 * 0.016
			const BaseRend = 0.85 * 0.016
			const AtmoSlack = math.max(0, BaseAtmo - 0.001)
			const RendSlack = math.max(0, BaseRend - 0.010)
			expect(RendBudget).to.be.near(BaseRend + AtmoSlack, 1e-6)
			expect(AtmoBudget).to.be.near(BaseAtmo + RendSlack, 1e-6)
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

			-- Under-budget frames must actively boost load upward toward the frame-time limit
			const BoostStart = Channel.RawScore
			for _ = 1, 20 do
				ControllerTheoryMath.StepChannel(Channel, 0.023, 0.010, 1 / 40)
			end
			expect(Channel.RawScore > BoostStart + 0.5).to.equal(true)
		end)
	end)

	describe("ResourceController & VirtualEngine Representatives", function()
		beforeEach(function()
			ResourceController.Reset()
			ResourceController.SetEnabled(true)
		end)

		it("defaults to configured FPS target frame time minus 2 ms headroom and updates usable budget live", function()
			const State = ResourceController.State
			expect(State.TargetFrameTime).to.be.near(1 / 60, 1e-6)
			expect(State.Headroom).to.be.near(0.002, 1e-6)
			expect(State.FreeTimeReserve).to.be.near(0.002, 1e-6)
			expect(State.UsableFrameTime).to.be.near((1 / 60) - 0.002, 1e-6)
			expect(ResourceController.GetUsableFrameTime()).to.be.near((1 / 60) - 0.002, 1e-6)

			ResourceController.SetTargetFps(50)
			expect(State.TargetFrameTime).to.be.near(0.020, 1e-6)
			expect(State.UsableFrameTime).to.be.near(0.018, 1e-6)

			ResourceController.SetHeadroomMs(6)
			expect(State.Headroom).to.be.near(0.006, 1e-6)
			expect(State.FreeTimeReserve).to.be.near(0.006, 1e-6)
			expect(State.UsableFrameTime).to.be.near(0.014, 1e-6)

			ResourceController.SetTargetFrameTime(0.025)
			ResourceController.SetFreeTimeReserveMs(2)
			expect(State.TargetFrameTime).to.be.near(0.025, 1e-6)
			expect(State.Headroom).to.be.near(0.002, 1e-6)
			expect(State.UsableFrameTime).to.be.near(0.023, 1e-6)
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
			expect(MaxRecompHi).to.equal(96)
			expect(RebuildHi).to.equal(1)
			expect(SamplesHi).to.equal(17)

			const MaxRecompMid, RebuildMid, SamplesMid = AtmosphereShadowRep.Interpret(50)
			expect(MaxRecompMid < 96 and MaxRecompMid > 4).to.equal(true)
			expect(RebuildMid > 1 and RebuildMid < 12).to.equal(true)
			expect(SamplesMid).to.equal(9)

			const MaxRecompLo, RebuildLo, SamplesLo = AtmosphereShadowRep.Interpret(5)
			expect(MaxRecompLo <= 10).to.equal(true)
			expect(RebuildLo >= 10).to.equal(true)
			expect(SamplesLo).to.equal(1)

			local AppliedRecompute = 0 :: number
			local AppliedInterval = 0 :: number
			const MockShadows = {
				SetQualityBudget = function(MaxRecomp: number, RebuildInt: number)
					AppliedRecompute = MaxRecomp
					AppliedInterval = RebuildInt
				end,
			}

			AtmosphereShadowRep.ApplyBudgets(MockShadows, nil, 10)
			expect(AppliedRecompute <= 16).to.equal(true)
			expect(AppliedInterval >= 10).to.equal(true)

			AtmosphereShadowRep.ApplyBudgets(MockShadows, nil, 100)
			expect(AppliedRecompute).to.equal(96)
			expect(AppliedInterval).to.equal(1)
		end)

		it("scales and toggles worker entity projection/chunking budgets via RenderingRep", function()
			const PrevEnabled = RenderingRep.IsWorkerEntitiesEnabled()
			RenderingRep.SetWorkerEntitiesEnabled(true)

			const MaxHi, SubHi, FarHi = RenderingRep.InterpretWorkerEntities(100)
			expect(MaxHi).to.equal(0)
			expect(math.abs(SubHi - 0.25) < 1e-4).to.equal(true)
			expect(FarHi >= 199).to.equal(true)

			const MaxMid, SubMid, FarMid = RenderingRep.InterpretWorkerEntities(50)
			const MaxLo, SubLo, FarLo = RenderingRep.InterpretWorkerEntities(5)
			expect(MaxMid > MaxLo and MaxLo >= 64).to.equal(true)
			expect(SubLo > SubMid and SubMid > SubHi).to.equal(true)
			expect(FarLo < FarMid and FarMid < FarHi).to.equal(true)

			const MockCam: any = {}
			RenderingRep.ApplyWorkerEntitiesBudget(MockCam, 25)
			expect(MockCam.MaxEntitiesPerWorker > 0).to.equal(true)
			expect(MockCam.SubPixelCull > 0.25).to.equal(true)
			expect(MockCam.StageFarClip < FarHi).to.equal(true)

			RenderingRep.SetWorkerEntitiesEnabled(false)
			expect(RenderingRep.IsWorkerEntitiesEnabled()).to.equal(false)
			const MaxOff, SubOff, FarOff = RenderingRep.InterpretWorkerEntities(5)
			expect(MaxOff).to.equal(0)
			expect(math.abs(SubOff - 0.25) < 1e-4).to.equal(true)
			expect(FarOff).to.equal(FarHi)

			RenderingRep.SetWorkerEntitiesEnabled(PrevEnabled)
		end)
	end)
end
