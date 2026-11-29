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
const ClientFolder = Players.LocalPlayer:WaitForChild("PlayerScripts"):WaitForChild("Client")

const EcsStorage = require(ClientFolder:WaitForChild("EcsStorage"))
const SkyOcclusion = require(ClientFolder:WaitForChild("SkyOcclusion"))
const ControllerTheory = require(SystemsFolder:WaitForChild("ControllerTheory"))
const Renderer = require(SystemsFolder:WaitForChild("Render"))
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

			const HostFolder = Instance.new("Folder")
			const TestRenderer = Renderer.New({
				Width = 64,
				Height = 64,
				GuiName = "HeadlessSpecGui",
				Storage = IsolatedStorage,
				MatchViewportAspect = false,
			})
			TestRenderer:Init(HostFolder, false)
			const Ok = TestRenderer:DrawFrame(IsolatedStorage, 1, CFrame.new(0, 0, 0), 70)
			expect(Ok).to.equal(true)
			expect(TestRenderer.PixelBuffer ~= nil).to.equal(true)
			if TestRenderer.PixelBuffer then
				expect(buffer.readu32(TestRenderer.PixelBuffer, 0)).to.equal(0)
				const CenterOff = (32 * 64 + 32) * 4
				expect(bit32.rshift(buffer.readu32(TestRenderer.PixelBuffer, CenterOff), 24)).to.equal(255)
			end
			TestRenderer:Destroy()
			HostFolder:Destroy()
		end)
	end)
end
