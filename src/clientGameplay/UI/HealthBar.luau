--!strict
--!native
--!optimize 2

--[=[
	@class HealthBar
	Client HUD health bar synced from both the `Player` OOP object and server `Combat` updates.
]=]

-- Services --
const Players = game:GetService("Players") :: Players
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage
const TweenService = game:GetService("TweenService") :: TweenService

-- Static References --
const SharedGameplay = ReplicatedStorage:WaitForChild("SharedGameplay")
const ClientGameplay = script.Parent.Parent

-- Libraries --
const DamageConfigs = require(SharedGameplay:WaitForChild("Configs"):WaitForChild("DamageConfigs"))
const PlayerFacade = require(SharedGameplay:WaitForChild("SubSystems"):WaitForChild("Player"))
const Combat = require(ClientGameplay:WaitForChild("Combat"))

-- Configs --
const DEFAULT_MAX_HEALTH = DamageConfigs.MaxHealth :: number
const BAR_SIZE = Vector2.new(300, 22)
const BOTTOM_OFFSET = 24 :: number
const FULL_COLOR = Color3.fromRGB(80, 200, 90)
const EMPTY_COLOR = Color3.fromRGB(215, 55, 55)
const TWEEN_INFO = TweenInfo.new(0.15, Enum.EasingStyle.Quad, Enum.EasingDirection.Out)

-- Variables --
local Initialized = false :: boolean

-- Tables --
local HealthBar = {}

-- Functions --

-- ============================================================================
-- 1. INITIALIZATION
-- ============================================================================

--[=[
	Builds the client HealthBar ScreenGui and binds it to `Player.HealthChanged`
	and `Combat.HealthChanged`.
]=]
function HealthBar.Initialize()
	if Initialized then
		return
	end

	const LocalPlayer = Players.LocalPlayer :: Player
	const PlayerGui = LocalPlayer:WaitForChild("PlayerGui", 10) :: PlayerGui?
	if not PlayerGui then
		warn("[HealthBar] PlayerGui didn't load, no health bar")
		return
	end

	Initialized = true

	const ScreenGui = Instance.new("ScreenGui")
	ScreenGui.Name = "HealthBar"
	ScreenGui.ResetOnSpawn = false
	ScreenGui.IgnoreGuiInset = true
	ScreenGui.DisplayOrder = 10

	const Background = Instance.new("Frame")
	Background.Name = "Background"
	Background.AnchorPoint = Vector2.new(0.5, 1)
	Background.Position = UDim2.new(0.5, 0, 1, -BOTTOM_OFFSET)
	Background.Size = UDim2.fromOffset(BAR_SIZE.X, BAR_SIZE.Y)
	Background.BackgroundColor3 = Color3.fromRGB(25, 25, 25)
	Background.BackgroundTransparency = 0.25
	Background.BorderSizePixel = 0
	Background.Parent = ScreenGui

	const BackgroundCorner = Instance.new("UICorner")
	BackgroundCorner.CornerRadius = UDim.new(0, 6)
	BackgroundCorner.Parent = Background

	const Fill = Instance.new("Frame")
	Fill.Name = "Fill"
	Fill.Size = UDim2.fromScale(1, 1)
	Fill.BackgroundColor3 = FULL_COLOR
	Fill.BorderSizePixel = 0
	Fill.Parent = Background

	const FillCorner = Instance.new("UICorner")
	FillCorner.CornerRadius = UDim.new(0, 6)
	FillCorner.Parent = Fill

	const Label = Instance.new("TextLabel")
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

	const Update = function(Health: number, MaxHealthOverride: number?)
		const MaxHP = MaxHealthOverride or DEFAULT_MAX_HEALTH :: number
		const Ratio = math.clamp(Health / MaxHP, 0, 1) :: number
		TweenService:Create(Fill, TWEEN_INFO, {
			Size = UDim2.fromScale(Ratio, 1),
			BackgroundColor3 = EMPTY_COLOR:Lerp(FULL_COLOR, Ratio),
		}):Play()
		Label.Text = `{math.ceil(Health)} / {MaxHP}`
	end

	Combat.HealthChanged:Connect(function(UserId: number, Health: number)
		if UserId == LocalPlayer.UserId then
			Update(Health, DEFAULT_MAX_HEALTH)
		end
	end)

	PlayerFacade.HealthChanged:Connect(function(NewHealth: number, MaxHealth: number)
		Update(NewHealth, MaxHealth)
	end)

	const PlayerData = PlayerFacade.GetData()
	Update(PlayerData.Health, PlayerData.MaxHealth)
end

return HealthBar
