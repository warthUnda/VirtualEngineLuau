-- renderer module
-- handles rendering related systems

local AssetService = game:GetService("AssetService")
local Players = game:GetService("Players")

local RendererConfigs = require(game.ReplicatedStorage.Shared.Configs.RendererConfigs)
local EcsTypes = require(game.ReplicatedStorage.Shared.Types.EcsTypes)
local DrawModule = require(script.DrawModule)

local IMAGE_SIZE = Vector2.new(RendererConfigs.Width, RendererConfigs.Height)

-- how long we wait for PlayerGui before giving up (seconds)
local PLAYER_GUI_TIMEOUT = 10

local Renderer = {}
Renderer.__index = Renderer

export type Renderer = typeof(setmetatable(
	{} :: {
		Enabled: boolean,
		PixelBuffer: buffer,
		EditableImage: EditableImage?,
		ScreenGui: ScreenGui?,
		ImageLabel: ImageLabel?,
		WarnedDisabled: boolean,
		WarnedNoCamera: boolean,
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
		-- so we only warn once instead of spamming the output every frame
		WarnedDisabled = false,
		WarnedNoCamera = false,
	}, Renderer)

	return self
end

function Renderer:DrawFrame(ecsStorage: EcsTypes.EcsStorageTable): buffer?
	if not self.Enabled then
		if not self.WarnedDisabled then
			self.WarnedDisabled = true
			warn("[Renderer] DrawFrame was called but the renderer isn't enabled. Did you call Initialize()?")
		end
		return nil
	end

	local camera = workspace.CurrentCamera
	if not camera then
		if not self.WarnedNoCamera then
			self.WarnedNoCamera = true
			warn("[Renderer] There's no CurrentCamera yet, skipping this frame.")
		end
		return nil
	end

	local pixelBuffer = DrawModule.DrawScene(ecsStorage, camera.CFrame, camera.FieldOfView, self.PixelBuffer)
	if self.EditableImage then
		self.EditableImage:WritePixelsBuffer(Vector2.zero, IMAGE_SIZE, pixelBuffer)
	end

	return pixelBuffer
end

function Renderer:Initialize()
	-- already running, nothing to do
	if self.Enabled then
		return
	end

	if not self.EditableImage then
		-- don't wait forever, if PlayerGui never shows up we want to know about it
		local playerGui = Players.LocalPlayer:WaitForChild("PlayerGui", PLAYER_GUI_TIMEOUT)
		if not playerGui then
			warn("[Renderer] PlayerGui didn't load within " .. PLAYER_GUI_TIMEOUT .. " seconds, renderer not started.")
			return
		end

		-- creating the image can fail, so wrap it
		local success, editableImage = pcall(function()
			return AssetService:CreateEditableImage({ Size = IMAGE_SIZE })
		end)
		if not success or not editableImage then
			warn("[Renderer] Couldn't create the EditableImage: " .. tostring(editableImage))
			return
		end
		self.EditableImage = editableImage

		local screenGui = Instance.new("ScreenGui")
		screenGui.Name = "VirtualEngineRenderer"
		screenGui.IgnoreGuiInset = true
		screenGui.ResetOnSpawn = false
		screenGui.Parent = playerGui

		local imageLabel = Instance.new("ImageLabel")
		imageLabel.Name = "FrameDisplay"
		imageLabel.Size = UDim2.fromScale(1, 1)
		imageLabel.BackgroundTransparency = 1
		imageLabel.ResampleMode = Enum.ResamplerMode.Pixelated
		imageLabel.ImageContent = Content.fromObject(editableImage)
		imageLabel.Parent = screenGui

		self.ScreenGui = screenGui
		self.ImageLabel = imageLabel
	end

	self.WarnedDisabled = false
	self.WarnedNoCamera = false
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