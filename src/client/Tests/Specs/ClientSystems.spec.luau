--!strict
--!native
--!optimize 2

--[=[
	@class ClientSystemsSpec
	Client-boundary TestEZ specification verifying `EcsStorage`, `SkyOcclusion`
	adaptive sampling, `ControllerTheory`, and headless `Renderer` frame execution.
]=]

const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage
const Players = game:GetService("Players") :: Players

const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const SystemsFolder = SharedFolder:WaitForChild("Systems")
const RenderFolder = SystemsFolder:WaitForChild("Render")
const ClientFolder = Players.LocalPlayer:WaitForChild("PlayerScripts"):WaitForChild("Client")

const EcsStorage = require(ClientFolder:WaitForChild("EcsStorage"))
const SkyOcclusion = require(ClientFolder:WaitForChild("SkyOcclusion"))
const ControllerTheory = require(SystemsFolder:WaitForChild("ControllerTheory"))
const RendererModuleFolder = RenderFolder:WaitForChild("Renderer")
const Renderer = require(RendererModuleFolder)
const SettingsComponent = require(SystemsFolder:WaitForChild("Ecs"))
const ComponentLibrary = require(SystemsFolder:WaitForChild("Ecs"):WaitForChild("ComponentLibrary"))

return function()
	describe("Client EcsStorage & SkyOcclusion", function()
		it("exposes 4-byte aligned ECS storage and adaptive SkyOcclusion sample count", function()
			const Storage = EcsStorage.GetStorage()
			expect(Storage ~= nil).to.equal(true)
			expect(Storage.ActiveFlags ~= nil).to.equal(true)

			const PrevSamples = SkyOcclusion.GetSampleCount()
			SkyOcclusion.SetSampleCount(5)
			expect(SkyOcclusion.GetSampleCount()).to.equal(5)
			SkyOcclusion.SetSampleCount(PrevSamples)
		end)

		it("skips stationary unanchored parts in UpdateMovingParts and updates moved CFrames", function()
			const Storage = EcsStorage.GetStorage()
			const TestPart = Instance.new("Part")
			TestPart.Anchored = false
			TestPart.Size = Vector3.new(2, 2, 2)
			TestPart.CFrame = CFrame.new(10, 50, 10)
			TestPart.Parent = workspace

			expect(EcsStorage.AddPart(TestPart)).to.equal(true)
			const Handle = EcsStorage.GetHandleFromPart(TestPart)
			expect(Handle ~= nil).to.equal(true)
			if not Handle then
				TestPart:Destroy()
				return
			end

			const Id = Handle.Id
			const VersionBuf = Storage.VersionBuffer :: buffer
			const InitialVer = buffer.readu32(VersionBuf, (Id - 1) * 4)

			for _ = 1, 20 do
				EcsStorage.UpdateMovingParts()
			end
			expect(buffer.readu32(VersionBuf, (Id - 1) * 4)).to.equal(InitialVer)

			TestPart.CFrame = CFrame.new(24, 52, 10)
			for _ = 1, 20 do
				EcsStorage.UpdateMovingParts()
			end
			expect(buffer.readu32(VersionBuf, (Id - 1) * 4) > InitialVer).to.equal(true)
			const Pos = ComponentLibrary.ReadPositionComponent(Id, Storage)
			expect(math.abs(Pos.X - 24) < 1e-3 and math.abs(Pos.Y - 52) < 1e-3).to.equal(true)

			TestPart:Destroy()
			EcsStorage.UpdateMovingParts()
			expect(EcsStorage.IsAlive(Handle)).to.equal(false)
		end)
	end)

	describe("Client Headless Renderer & ControllerTheory", function()
		it("renders an isolated scene synchronously without workers and preserves transparent sky", function()
			expect(ControllerTheory.RenderingRep.GetScore() >= 1).to.equal(true)

			const IsolatedStorage = SettingsComponent.CreateStorage(8)
			const Id = SettingsComponent.AllocateEntity(IsolatedStorage)
			ComponentLibrary.AddSettingsComponent(Id, IsolatedStorage)
			ComponentLibrary.AddPositionComponent(Vector3.new(0, 0, -10), Id, IsolatedStorage)
			ComponentLibrary.AddSizeComponent(Vector3.new(4, 4, 2), Id, IsolatedStorage)
			ComponentLibrary.AddDirectionComponent(
				Vector3.new(1, 0, 0),
				Vector3.new(0, 1, 0),
				Vector3.new(0, 0, -1),
				Id,
				IsolatedStorage
			)
			ComponentLibrary.AddVisualComponent(240, 120, 60, Id, IsolatedStorage)

			const LifecycleModule = RendererModuleFolder:FindFirstChild("RendererLifecycleHelper") :: ModuleScript?
			expect(LifecycleModule ~= nil).to.equal(true)
			if not LifecycleModule then
				return
			end
			const RendererLifecycleHelper = require(LifecycleModule)

			const HostFolder = Instance.new("Folder")
			const TestRenderer = RendererLifecycleHelper.New({
				Width = 64,
				Height = 64,
				GuiName = "HeadlessSpecGui",
				Storage = IsolatedStorage,
				MatchViewportAspect = false,
			})
			const RendererAny = TestRenderer :: { [string]: any }
			expect(RendererAny.CachedCameraCFrame).to.equal(nil)
			expect(RendererAny.CachedCameraFOV).to.equal(nil)
			expect(RendererAny.CachedProjWidth).to.equal(nil)
			expect(RendererAny.CachedProjHeight).to.equal(nil)

			TestRenderer:Init(HostFolder, false)
			const Ok = TestRenderer:DrawFrame(IsolatedStorage, 1, CFrame.new(0, 0, 0), 70)
			expect(Ok).to.equal(true)
			expect(RendererAny.CachedCameraCFrame).to.equal(nil)
			expect(RendererAny.CachedCameraFOV).to.equal(nil)
			expect(RendererAny.CachedProjWidth).to.equal(nil)
			expect(RendererAny.CachedProjHeight).to.equal(nil)
			expect(TestRenderer.PixelBuffer ~= nil).to.equal(true)
			if TestRenderer.PixelBuffer then
				expect(buffer.readu32(TestRenderer.PixelBuffer, 0)).to.equal(0)
				const CenterOff = (32 * 64 + 32) * 4
				expect(bit32.rshift(buffer.readu32(TestRenderer.PixelBuffer, CenterOff), 24)).to.equal(255)
			end

			const FlowEmptyOk = Renderer.DrawFrame(TestRenderer, IsolatedStorage, 0, CFrame.new(0, 0, 0), 70)
			expect(FlowEmptyOk).to.equal(true)
			if TestRenderer.PixelBuffer then
				const CenterOff = (32 * 64 + 32) * 4
				expect(buffer.readu32(TestRenderer.PixelBuffer, CenterOff)).to.equal(0)
			end

			TestRenderer:Destroy()
			HostFolder:Destroy()
		end)

		it("exposes only DrawFrame on Renderer without RendererFlow and handles completions in RendererCallbackHelper", function()
			expect(RendererModuleFolder:FindFirstChild("RendererFlow")).to.equal(nil)
			const RendererModAny = Renderer :: { [string]: any }
			expect(type(RendererModAny.DrawFrame)).to.equal("function")
			expect(RendererModAny.New).to.equal(nil)
			expect(RendererModAny.Init).to.equal(nil)
			expect(RendererModAny.Destroy).to.equal(nil)

			const LifecycleModule = RendererModuleFolder:FindFirstChild("RendererLifecycleHelper") :: ModuleScript?
			const CallbackModule = RendererModuleFolder:FindFirstChild("RendererCallbackHelper") :: ModuleScript?
			expect(LifecycleModule ~= nil and CallbackModule ~= nil).to.equal(true)
			if not LifecycleModule or not CallbackModule then
				return
			end

			const RendererLifecycleHelper = require(LifecycleModule)
			const RendererCallbackHelper = require(CallbackModule)
			local FeedbackTotal: number? = nil
			const MockRenderer = RendererLifecycleHelper.New({
				Width = 64,
				Height = 64,
				MatchViewportAspect = false,
				OnControllerFeedback = function(Total: number)
					FeedbackTotal = Total
				end,
			})
			const MockState = MockRenderer :: { [string]: any }
			MockState.CurrentFrame = 7
			MockState.ExpectedWorkers = 2
			MockState.FrameInFlight = true
			MockState.LastGatherCpuTime = 0.01
			MockState.MaxStageCpuTime = 0.02

			RendererCallbackHelper.OnBandReturned(MockState, 6, 0.5, 0.5, 1)
			expect(MockState.Received).to.equal(0)

			RendererCallbackHelper.OnBandReturned(MockState, 7, 0.03, 0.005, 1)
			expect(MockState.Received).to.equal(1)
			expect(MockState.FrameInFlight).to.equal(true)
			expect(MockState.WorkerRasterCpuTimes[1]).to.equal(0.03)

			RendererCallbackHelper.OnBandReturned(MockState, 7, 0.04, 0.005, 2)
			expect(MockState.Received).to.equal(0)
			expect(MockState.FrameInFlight).to.equal(false)
			expect(MockState.QuadRenderer.LastCompositedFrame).to.equal(7)
			expect(math.abs((FeedbackTotal or 0) - 0.08) < 1e-5).to.equal(true)
			MockRenderer:Destroy()
		end)

		it("caches SkyOcclusion clear fraction across identical camera and sun queries", function()
			const IsolatedStorage = SettingsComponent.CreateStorage(8)
			const BlockId = SettingsComponent.AllocateEntity(IsolatedStorage)
			ComponentLibrary.AddSettingsComponent(BlockId, IsolatedStorage)
			ComponentLibrary.AddPositionComponent(Vector3.new(0, 20, -20), BlockId, IsolatedStorage)
			ComponentLibrary.AddSizeComponent(Vector3.new(30, 30, 4), BlockId, IsolatedStorage)
			ComponentLibrary.AddDirectionComponent(
				Vector3.new(1, 0, 0),
				Vector3.new(0, 1, 0),
				Vector3.new(0, 0, -1),
				BlockId,
				IsolatedStorage
			)

			const MockRenderer: any = { CurrentFrame = 1, CullBvh = nil }
			SkyOcclusion.Update(MockRenderer, IsolatedStorage, 1)
			const FirstClear = SkyOcclusion.GetClearFraction(Vector3.new(0, 0.7, -0.7).Unit, math.rad(2.5))
			const SecondClear = SkyOcclusion.GetClearFraction(Vector3.new(0, 0.7, -0.7).Unit, math.rad(2.5))
			expect(FirstClear).to.equal(SecondClear)
		end)
	end)
end
