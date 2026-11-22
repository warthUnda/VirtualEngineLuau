-- health bar for the local player, built in code so StarterGui stays empty
-- the numbers come from Combat (the server), the client never decides health

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local TweenService = game:GetService("TweenService")

local SharedGameplay = ReplicatedStorage:WaitForChild("SharedGameplay")
local ClientGameplay = script.Parent.Parent

local DamageConfigs = require(SharedGameplay:WaitForChild("Configs"):WaitForChild("DamageConfigs"))
local Combat = require(ClientGameplay:WaitForChild("Combat"))

local MaxHealth = DamageConfigs.MaxHealth

local BAR_SIZE = Vector2.new(300, 22)
local BOTTOM_OFFSET = 24
local FULL_COLOR = Color3.fromRGB(80, 200, 90)
local EMPTY_COLOR = Color3.fromRGB(215, 55, 55)
local TWEEN_INFO = TweenInfo.new(0.15, Enum.EasingStyle.Quad, Enum.EasingDirection.Out)

local HealthBar = {}

local Initialized = false

function HealthBar.Initialize()
	if Initialized then
		return
	end

	local LocalPlayer = Players.LocalPlayer
	local PlayerGui = LocalPlayer:WaitForChild("PlayerGui", 10)
	if not PlayerGui then
		warn("[HealthBar] PlayerGui didn't load, no health bar")
		return
	end

	Initialized = true

	local ScreenGui = Instance.new("ScreenGui")
	ScreenGui.Name = "HealthBar"
	ScreenGui.ResetOnSpawn = false
	ScreenGui.IgnoreGuiInset = true
	-- the renderer gui covers the whole screen so this needs to be above it
	ScreenGui.DisplayOrder = 10

	local Background = Instance.new("Frame")
	Background.Name = "Background"
	Background.AnchorPoint = Vector2.new(0.5, 1)
	Background.Position = UDim2.new(0.5, 0, 1, -BOTTOM_OFFSET)
	Background.Size = UDim2.fromOffset(BAR_SIZE.X, BAR_SIZE.Y)
	Background.BackgroundColor3 = Color3.fromRGB(25, 25, 25)
	Background.BackgroundTransparency = 0.25
	Background.BorderSizePixel = 0
	Background.Parent = ScreenGui

	local BackgroundCorner = Instance.new("UICorner")
	BackgroundCorner.CornerRadius = UDim.new(0, 6)
	BackgroundCorner.Parent = Background

	local Fill = Instance.new("Frame")
	Fill.Name = "Fill"
	Fill.Size = UDim2.fromScale(1, 1)
	Fill.BackgroundColor3 = FULL_COLOR
	Fill.BorderSizePixel = 0
	Fill.Parent = Background

	local FillCorner = Instance.new("UICorner")
	FillCorner.CornerRadius = UDim.new(0, 6)
	FillCorner.Parent = Fill

	local Label = Instance.new("TextLabel")
	Label.Name = "Label"
	Label.Size = UDim2.fromScale(1, 1)
	Label.BackgroundTransparency = 1
	Label.Font = Enum.Font.GothamBold
	Label.TextSize = 14
	Label.TextColor3 = Color3.new(1, 1, 1)
	Label.TextStrokeTransparency = 0.5
	Label.ZIndex = 2
	Label.Parent = Background

	ScreenGui.Parent = PlayerGui

	local function Update(Health: number)
		local Ratio = math.clamp(Health / MaxHealth, 0, 1)

		TweenService:Create(Fill, TWEEN_INFO, {
			Size = UDim2.fromScale(Ratio, 1),
			BackgroundColor3 = EMPTY_COLOR:Lerp(FULL_COLOR, Ratio),
		}):Play()

		Label.Text = `{Health} / {MaxHealth}`
	end

	Combat.HealthChanged:Connect(function(UserId: number, Health: number)
		if UserId == LocalPlayer.UserId then
			Update(Health)
		end
	end)

	-- whatever we already know, the sync might have landed before this ran
	Update(Combat.GetHealth(LocalPlayer.UserId))
end

return HealthBar