--!strict
--!optimize 2

--[=[
	@class ClientSystemsSpec
	Client-boundary TestEZ specification verifying `EcsStorage`, `SkyOcclusion`
	adaptive sampling, `ControllerTheory`, and headless `Renderer` frame execution.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage
const Players = game:GetService("Players") :: Players

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const SystemsFolder = SharedFolder:WaitForChild("Systems")
const ClientFolder = Players.LocalPlayer:WaitForChild("PlayerScripts"):WaitForChild("Client")
const RenderFolder = ClientFolder:WaitForChild("Systems"):WaitForChild("Render")

-- Libraries --
const EcsStorage = require(ClientFolder:WaitForChild("EcsStorage"))
const SkyOcclusion = require(ClientFolder:WaitForChild("SkyOcclusion"))
const Sun = require(ClientFolder:WaitForChild("Sun"))
const RenderConfig = require(SharedFolder:WaitForChild("Configs"):WaitForChild("RenderConfig"))
const ControllerTheory = require(SystemsFolder:WaitForChild("ControllerTheory"))
const RendererModuleFolder = RenderFolder:WaitForChild("Renderer")
const Renderer = require(RendererModuleFolder)
const Shadows = require(RenderFolder:WaitForChild("Shadows"))
const SettingsComponent = require(SystemsFolder:WaitForChild("Ecs"))
const ComponentLibrary = require(SystemsFolder:WaitForChild("Ecs"):WaitForChild("ComponentLibrary"))

-- Functions --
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

		it("remains untied from workspace part movement and deletion after ingestion", function()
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

			TestPart.CFrame = CFrame.new(24, 52, 10)
			for _ = 1, 5 do
				EcsStorage.UpdateMovingParts()
			end
			expect(buffer.readu32(VersionBuf, (Id - 1) * 4)).to.equal(InitialVer)
			const Pos = ComponentLibrary.ReadPositionComponent(Id, Storage)
			expect(math.abs(Pos.X - 10) < 1e-3 and math.abs(Pos.Y - 50) < 1e-3).to.equal(true)

			TestPart:Destroy()
			EcsStorage.UpdateMovingParts()
			expect(EcsStorage.IsAlive(Handle)).to.equal(true)

			expect(EcsStorage.FreeEntity(Id)).to.equal(true)
			expect(EcsStorage.IsAlive(Handle)).to.equal(false)
		end)
	end)

	describe("Client Headless Renderer & ControllerTheory", function()
		it("renders an isolated scene synchronously without workers and preserves transparent sky", function()
			expect(ControllerTheory.RenderingRep.GetScore() >= 1).to.equal(true)
			ControllerTheory.AtmosphereShadowRep.ApplyBudgets(Shadows, nil, 10)
			const AppliedRecompute, AppliedInterval = Shadows.GetQualityBudget()
			expect(AppliedRecompute <= 16 and AppliedInterval >= 10).to.equal(true)
			ControllerTheory.AtmosphereShadowRep.ApplyBudgets(Shadows, nil, 100)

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
				TargetFps = 0,
			})
			const RendererAny = TestRenderer :: { [string]: any }
			expect(RendererAny.CachedCameraCFrame).to.equal(nil)
			expect(RendererAny.CachedCameraFOV).to.equal(nil)
			expect(RendererAny.CachedProjWidth).to.equal(nil)
			expect(RendererAny.CachedProjHeight).to.equal(nil)

			TestRenderer:Init(HostFolder, false)
			expect(TestRenderer.ImageLabel ~= nil).to.equal(true)
			if TestRenderer.ImageLabel then
				expect(TestRenderer.ImageLabel.ResampleMode).to.equal(Enum.ResamplerMode.Pixelated)
			end
			const ScanlineOverlay = if TestRenderer.ScreenGui
				then TestRenderer.ScreenGui:FindFirstChild("ScanlineOverlay") :: ImageLabel?
				else nil
			expect(ScanlineOverlay ~= nil).to.equal(true)
			if ScanlineOverlay and TestRenderer.ImageLabel then
				expect(ScanlineOverlay.ScaleType).to.equal(Enum.ScaleType.Tile)
				expect(ScanlineOverlay.ResampleMode).to.equal(Enum.ResamplerMode.Pixelated)
				expect(ScanlineOverlay.ZIndex > TestRenderer.ImageLabel.ZIndex).to.equal(true)
				const FixedBandCount = (RenderConfig :: { [string]: any }).ScanlineBandCount :: number?
				expect(type(FixedBandCount) == "number" and (FixedBandCount :: number) >= 1).to.equal(true)
				if FixedBandCount ~= nil then
					expect(math.abs(ScanlineOverlay.TileSize.Y.Scale - (1 / FixedBandCount)) < 1e-6).to.equal(true)
				end
			end
			const ScanlineImage = RendererAny.ScanlineImage :: EditableImage?
			expect(ScanlineImage ~= nil).to.equal(true)
			if ScanlineImage then
				expect(ScanlineImage.Size).to.equal(Vector2.new(1, 2))
				const MaskBytes = ScanlineImage:ReadPixelsBuffer(Vector2.zero, Vector2.new(1, 2))
				expect(buffer.readu32(MaskBytes, 0)).to.equal(0xFF000000)
				expect(buffer.readu32(MaskBytes, 4)).to.equal(0)
			end

			const Ok = TestRenderer:DrawFrame(IsolatedStorage, 1, CFrame.new(0, 0, 0), 70)
			expect(Ok).to.equal(true)
			expect(RendererAny.CachedCameraCFrame).to.equal(nil)
			expect(RendererAny.CachedCameraFOV).to.equal(nil)
			expect(RendererAny.CachedProjWidth).to.equal(nil)
			expect(RendererAny.CachedProjHeight).to.equal(nil)
			expect(TestRenderer.ImageSize).to.equal(Vector2.new(64, 32))
			expect(TestRenderer.PixelBuffer ~= nil).to.equal(true)
			local Frame1Phase0Color = 0 :: number
			if TestRenderer.PixelBuffer then
				expect(buffer.len(TestRenderer.PixelBuffer)).to.equal(64 * 32 * 4)
				expect(buffer.readu32(TestRenderer.PixelBuffer, 0)).to.equal(0)
				-- Frame 1 (post-init/resize seed) populates both Phase 0 and adjacent Phase 1 rows so no rows flash transparent
				const Phase0CenterOff = (16 * 64 + 32) * 4
				const Phase1CenterOff = (15 * 64 + 32) * 4
				Frame1Phase0Color = buffer.readu32(TestRenderer.PixelBuffer, Phase0CenterOff)
				expect(bit32.rshift(Frame1Phase0Color, 24)).to.equal(255)
				expect(bit32.rshift(buffer.readu32(TestRenderer.PixelBuffer, Phase1CenterOff), 24)).to.equal(255)
			end

			-- Frame 2 (steady-state FieldPhase 1) changes entity color: updates odd PackedY = 15 while preserving Frame 1's PackedY = 16
			ComponentLibrary.AddVisualComponent(40, 220, 180, Id, IsolatedStorage)
			const SecondOk = TestRenderer:DrawFrame(IsolatedStorage, 1, CFrame.new(0, 0, 0), 70)
			expect(SecondOk).to.equal(true)
			if TestRenderer.PixelBuffer then
				const Phase0CenterOff = (16 * 64 + 32) * 4
				const Phase1CenterOff = (15 * 64 + 32) * 4
				const Phase0After = buffer.readu32(TestRenderer.PixelBuffer, Phase0CenterOff)
				const Phase1After = buffer.readu32(TestRenderer.PixelBuffer, Phase1CenterOff)
				expect(Phase0After).to.equal(Frame1Phase0Color)
				expect(bit32.rshift(Phase1After, 24)).to.equal(255)
				expect(Phase1After ~= Frame1Phase0Color).to.equal(true)
			end

			-- Downscaling locks ScanlineOverlay.TileSize to fixed ScanlineBandCount and seeds both interlace fields on the resize frame
			const BufferHelper = require(RenderFolder:WaitForChild("Rasterizer"):WaitForChild("BufferHelper"))
			TestRenderer.ResolutionScale = 0.5
			BufferHelper.SyncViewportAndScale(TestRenderer, nil)
			const DownscaleOk = TestRenderer:DrawFrame(IsolatedStorage, 1, CFrame.new(0, 0, 0), 70)
			expect(DownscaleOk).to.equal(true)
			expect(TestRenderer.ImageSize).to.equal(Vector2.new(32, 16))
			if ScanlineOverlay then
				const FixedBandCount = (RenderConfig :: { [string]: any }).ScanlineBandCount :: number?
				if FixedBandCount ~= nil then
					expect(math.abs(ScanlineOverlay.TileSize.Y.Scale - (1 / FixedBandCount)) < 1e-6).to.equal(true)
				end
			end
			if TestRenderer.PixelBuffer then
				const DownPhase0Off = (8 * 32 + 16) * 4
				const DownPhase1Off = (7 * 32 + 16) * 4
				expect(bit32.rshift(buffer.readu32(TestRenderer.PixelBuffer, DownPhase0Off), 24)).to.equal(255)
				expect(bit32.rshift(buffer.readu32(TestRenderer.PixelBuffer, DownPhase1Off), 24)).to.equal(255)
			end

			const FlowEmptyOk1 = Renderer.DrawFrame(TestRenderer, IsolatedStorage, 0, CFrame.new(0, 0, 0), 70)
			const FlowEmptyOk2 = Renderer.DrawFrame(TestRenderer, IsolatedStorage, 0, CFrame.new(0, 0, 0), 70)
			expect(FlowEmptyOk1 and FlowEmptyOk2).to.equal(true)
			if TestRenderer.PixelBuffer then
				const DownPhase0Off = (8 * 32 + 16) * 4
				const DownPhase1Off = (7 * 32 + 16) * 4
				expect(buffer.readu32(TestRenderer.PixelBuffer, DownPhase0Off)).to.equal(0)
				expect(buffer.readu32(TestRenderer.PixelBuffer, DownPhase1Off)).to.equal(0)
			end

			TestRenderer:Destroy()
			HostFolder:Destroy()
		end)

		it("renders uncapped by default and respects explicit TargetFps overrides", function()
			const LifecycleModule = RendererModuleFolder:FindFirstChild("RendererLifecycleHelper") :: ModuleScript?
			const StateModule = RendererModuleFolder:FindFirstChild("RendererStateHelper") :: ModuleScript?
			expect(LifecycleModule ~= nil and StateModule ~= nil).to.equal(true)
			if not LifecycleModule or not StateModule then
				return
			end
			const RendererLifecycleHelper = require(LifecycleModule)
			const RendererStateHelper = require(StateModule)

			const IsolatedStorage = SettingsComponent.CreateStorage(4)
			const HostFolder = Instance.new("Folder")
			const UncappedRenderer = RendererLifecycleHelper.New({
				Width = 32,
				Height = 32,
				GuiName = "UncappedSpecGui",
				Storage = IsolatedStorage,
				MatchViewportAspect = false,
			})
			expect(UncappedRenderer.TargetFps).to.equal(0)
			expect(UncappedRenderer.MinFrameInterval).to.equal(0)

			UncappedRenderer:Init(HostFolder, false)
			expect(UncappedRenderer:DrawFrame(IsolatedStorage, 0, CFrame.new(0, 0, 0), 70)).to.equal(true)
			expect(UncappedRenderer:DrawFrame(IsolatedStorage, 0, CFrame.new(0, 0, 0), 70)).to.equal(true)
			UncappedRenderer:Destroy()

			const PacedRenderer = RendererLifecycleHelper.New({
				Width = 32,
				Height = 32,
				GuiName = "PacingSpecGui",
				Storage = IsolatedStorage,
				MatchViewportAspect = false,
				TargetFps = 40,
			})
			expect(PacedRenderer.TargetFps).to.equal(40)
			expect(PacedRenderer.MinFrameInterval).to.be.near(1 / 40, 1e-6)

			PacedRenderer:Init(HostFolder, false)
			expect(PacedRenderer:DrawFrame(IsolatedStorage, 0, CFrame.new(0, 0, 0), 70)).to.equal(true)
			expect(PacedRenderer:DrawFrame(IsolatedStorage, 0, CFrame.new(0, 0, 0), 70)).to.equal(false)

			const SimState: any = { MinFrameInterval = 1 / 40, NextRenderClock = 0 }
			local RenderedFrames = 0 :: number
			for Tick = 0, 59 do
				if RendererStateHelper.ShouldRenderFrame(SimState, 10 + Tick * (1 / 60)) then
					RenderedFrames += 1
				end
			end
			expect(RenderedFrames).to.equal(40)

			-- After a long lag spike, render once and avoid burst catch-up on the immediate next tick.
			expect(RendererStateHelper.ShouldRenderFrame(SimState, 12.0)).to.equal(true)
			expect(RendererStateHelper.ShouldRenderFrame(SimState, 12.005)).to.equal(false)

			PacedRenderer:Destroy()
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
			expect(MockState.RasterInfo ~= nil).to.equal(true)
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

		it("renders simplified frame-based Sun visuals without glare or ghost overlays", function()
			const PlayerGui = Players.LocalPlayer:WaitForChild("PlayerGui") :: PlayerGui
			const RenderGui = PlayerGui:FindFirstChild(RenderConfig.RendererScreenGuiName) :: ScreenGui?
			Sun.Initialize()
			if RenderGui ~= nil then
				const Halo = RenderGui:FindFirstChild("SunHalo")
				expect(Halo ~= nil).to.equal(true)
				if Halo ~= nil then
					expect(Halo:IsA("Frame")).to.equal(true)
					expect(Halo:FindFirstChild("SunDisc") ~= nil).to.equal(true)
				end
				expect(RenderGui:FindFirstChild("SunGlare")).to.equal(nil)
				expect(RenderGui:FindFirstChild("SunGhost1")).to.equal(nil)
				expect(RenderGui:FindFirstChild("SunBloom")).to.equal(nil)
			end

			const IsolatedStorage = SettingsComponent.CreateStorage(4)
			const MockRenderer: any = {
				CurrentFrame = 2,
				CullBvh = nil,
				CameraFrame = {
					Pos = vector.zero,
					Right = vector.create(1, 0, 0),
					Up = vector.create(0, 1, 0),
					Look = vector.create(0, 0, -1),
					FocalLength = 100,
					Height = 100,
				},
			}
			Sun.Step(1 / 60, MockRenderer, IsolatedStorage, 0)
			expect(SkyOcclusion.GetSampleCount() >= 1).to.equal(true)
		end)
	end)
end
