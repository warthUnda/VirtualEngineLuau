-- renderer module
-- handles rendering related systems

local AssetService = game:GetService("AssetService")
local Players = game:GetService("Players")

local RendererConfigs = require(game.ReplicatedStorage.Shared.Configs.RendererConfigs)
local EcsTypes = require(game.ReplicatedStorage.Shared.Types.EcsTypes)
local DrawModule = require(script.DrawModule)

local IMAGE_SIZE = Vector2.new(RendererConfigs.Width, RendererConfigs.Height)

local Renderer = {}
Renderer.__index = Renderer

export type Renderer = typeof(setmetatable(
	{} :: {
		Enabled: boolean,
		PixelBuffer: buffer,
		EditableImage: EditableImage?,
		ScreenGui: ScreenGui?,
		ImageLabel: ImageLabel?,
	},
	Renderer
))

function Renderer.new(): Renderer
	local self = setmetatable({
		Enabled = false,
		PixelBuffer = buffer.create(RendererConfigs.Width * RendererConfigs.Height * 4),
		EditableImage = nil :: EditableImage?,
		ScreenGui = nil :: ScreenGui?,
		ImageLabel = nil :: ImageLabel?,
	}, Renderer)

	return self
end

function Renderer:DrawFrame(EcsStorageTable: EcsTypes.EcsStorageTable): buffer?
	if not self.Enabled then
		return nil
	end

	local Camera = workspace.CurrentCamera
	if not Camera then
		return nil
	end

	local PixelBuffer = DrawModule.DrawScene(EcsStorageTable, Camera.CFrame, Camera.FieldOfView, self.PixelBuffer)
	if self.EditableImage then
		self.EditableImage:WritePixelsBuffer(Vector2.zero, IMAGE_SIZE, PixelBuffer)
	end

	return PixelBuffer
end

function Renderer:Initialize()
	if not self.EditableImage then
		local EditableImg = AssetService:CreateEditableImage({ Size = IMAGE_SIZE })
		self.EditableImage = EditableImg

		local PlayerGui = Players.LocalPlayer:WaitForChild("PlayerGui")
		local ScreenGui = Instance.new("ScreenGui")
		ScreenGui.Name = "VirtualEngineRenderer"
		ScreenGui.IgnoreGuiInset = true
		ScreenGui.ResetOnSpawn = false
		ScreenGui.Parent = PlayerGui

		local ImageLabel = Instance.new("ImageLabel")
		ImageLabel.Name = "FrameDisplay"
		ImageLabel.Size = UDim2.fromScale(1, 1)
		ImageLabel.BackgroundTransparency = 1
		ImageLabel.ResampleMode = Enum.ResamplerMode.Pixelated
		ImageLabel.ImageContent = Content.fromObject(EditableImg)
		ImageLabel.Parent = ScreenGui

		self.ScreenGui = ScreenGui
		self.ImageLabel = ImageLabel
	end

	self.Enabled = true
end

function Renderer:Shutdown()
	self.Enabled = false

	if self.ScreenGui then
		self.ScreenGui:Destroy()
		self.ScreenGui = nil
		self.ImageLabel = nil
	end

	if self.EditableImage then
		self.EditableImage:Destroy()
		self.EditableImage = nil
	end
end

return Renderer
