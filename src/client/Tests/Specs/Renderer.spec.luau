--!strict
--!native
--!optimize 2

--[=[
	@class Renderer.spec
	TestEZ specifications verifying OOP Renderer instantiation, self-created ScreenGui
	and ImageLabel mounting, direct field access, and removal of RenderController
	and boilerplate getters/setters.
]=]

return function()
	const SpecEnv = getfenv() :: {
		describe: (string, () -> ()) -> (),
		it: (string, () -> ()) -> (),
		expect: (any) -> any,
	}
	const describe = SpecEnv.describe
	const it = SpecEnv.it
	const expect = SpecEnv.expect

	-- Services --
	const ReplicatedStorage = game:GetService("ReplicatedStorage")

	-- Static References --
	const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
	const RenderRoot = SharedFolder:WaitForChild("Utilities"):WaitForChild("Render")

	-- Libraries --
	const ECSMain = require(SharedFolder:WaitForChild("ECSMain"))
	const CameraLibrary = require(RenderRoot:WaitForChild("Camera"):WaitForChild("CameraLibrary"))
	const Renderer = require(RenderRoot)

	describe("1. OOP Renderer & Self-Created ScreenGui/ImageLabel", function()
		it("should instantiate an OOP Renderer object that creates its own ScreenGui and ImageLabel", function()
			const IsolatedStorage = ECSMain.CreateStorage(false)
			const CustomCam = CameraLibrary.New(CFrame.new(0, 5, 15), 70)
			const MountContainer = Instance.new("Folder")

			const RendererObj = Renderer.New({
				Width = 64,
				Height = 48,
				Storage = IsolatedStorage,
				Camera = CustomCam,
				GuiName = "SpecRendererGui",
			})

			expect(RendererObj.ClassName).to.equal("Renderer")
			expect(RendererObj.Width).to.equal(64)
			expect(RendererObj.Height).to.equal(48)
			expect(RendererObj.Camera).to.equal(CustomCam)

			RendererObj:Init(MountContainer, false)

			const CreatedGui = RendererObj.ScreenGui
			const CreatedLabel = RendererObj.ImageLabel
			expect(CreatedGui ~= nil).to.equal(true)
			expect(CreatedLabel ~= nil).to.equal(true)

			if CreatedGui and CreatedLabel then
				expect(CreatedGui.Parent).to.equal(MountContainer)
				expect(CreatedGui.Name).to.equal("SpecRendererGui")
				expect(CreatedGui.IgnoreGuiInset).to.equal(true)
				expect(CreatedGui.ResetOnSpawn).to.equal(false)
				expect(CreatedGui.Enabled).to.equal(true)

				expect(CreatedLabel.Parent).to.equal(CreatedGui)
				expect(CreatedLabel.Size).to.equal(UDim2.fromScale(1, 1))
				expect(CreatedLabel.BackgroundTransparency).to.equal(1)

				CreatedGui.Enabled = false
				expect(CreatedGui.Enabled).to.equal(false)
				CreatedGui.Enabled = true
				expect(CreatedGui.Enabled).to.equal(true)
			end

			RendererObj:Destroy()
			expect(RendererObj.ScreenGui).to.equal(nil)
			expect(#MountContainer:GetChildren()).to.equal(0)

			CustomCam:Destroy()
			MountContainer:Destroy()
		end)

		it("should omit RenderController, RenderLibrary, and boilerplate getters/setters", function()
			const ControllerFolder = RenderRoot:WaitForChild("Controller")
			expect(RenderRoot:FindFirstChild("RenderLibrary")).to.equal(nil)
			expect(ControllerFolder:FindFirstChild("RenderController")).to.equal(nil)

			const IsolatedStorage = ECSMain.CreateStorage(false)
			const RendererObj = Renderer.New({
				Width = 32,
				Height = 24,
				Storage = IsolatedStorage,
			})
			expect(RendererObj.ClassName).to.equal("Renderer")

			const RawRenderer = RendererObj :: any
			expect(RawRenderer.SetCamera).to.equal(nil)
			expect(RawRenderer.SetStorage).to.equal(nil)
			expect(RawRenderer.SetEnabled).to.equal(nil)
			expect(RawRenderer.SetResolution).to.equal(nil)
			expect(RawRenderer.GetScreenGui).to.equal(nil)
			expect(RawRenderer.GetImageLabel).to.equal(nil)
			expect(RawRenderer.GetEditableImage).to.equal(nil)

			RendererObj:Destroy()
		end)

		it("should cache camera basis SIMD vectors and projection scalars inside Renderer", function()
			const IsolatedStorage = ECSMain.CreateStorage(false)
			const CustomCam = CameraLibrary.New(CFrame.new(12, 34, 56) * CFrame.Angles(0, math.rad(90), 0), 75)
			const MountContainer = Instance.new("Folder")

			const RendererObj = Renderer.New({
				Width = 64,
				Height = 48,
				Storage = IsolatedStorage,
				Camera = CustomCam,
				GuiName = "SpecCacheGui",
			})
			RendererObj:Init(MountContainer, false)

			const DispatchedA = RendererObj:DrawFrame()
			expect(DispatchedA).to.equal(true)
			expect(RendererObj.CachedCameraPosVec.x).to.be.near(12, 1e-4)
			expect(RendererObj.CachedCameraPosVec.y).to.be.near(34, 1e-4)
			expect(RendererObj.CachedCameraPosVec.z).to.be.near(56, 1e-4)
			expect(RendererObj.CachedFocalLength > 0).to.equal(true)
			expect(RendererObj.CachedCameraFOV).to.equal(75)

			const PrevFocal = RendererObj.CachedFocalLength
			CustomCam:SetCFrame(CFrame.new(-5, 10, -20))
			CustomCam:ChangeFOV(90)

			const DispatchedB = RendererObj:DrawFrame()
			expect(DispatchedB).to.equal(true)
			expect(RendererObj.CachedCameraPosVec.x).to.be.near(-5, 1e-4)
			expect(RendererObj.CachedCameraPosVec.z).to.be.near(-20, 1e-4)
			expect(RendererObj.CachedCameraFOV).to.equal(90)
			expect(RendererObj.CachedFocalLength < PrevFocal).to.equal(true)

			RendererObj:Destroy()
			CustomCam:Destroy()
			MountContainer:Destroy()
		end)
	end)
end
