--!strict
--!optimize 2

--[=[
	@class Sky
	Ultra-lightweight 1x1 viewport sky backdrop driven by a 4-stop vertical `UIGradient`.
	Rebuilds the `ColorSequence` only when time-of-day (`Night.GetFactor()`) shifts and
	tracks camera pitch strictly via `UIGradient.Offset` with zero per-frame gradient allocations.
]=]

-- Services --
const Players = game:GetService("Players") :: Players
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage
const RunService = game:GetService("RunService") :: RunService

-- Static References --
const LocalPlayer = Players.LocalPlayer :: Player
const PlayerGui = LocalPlayer:WaitForChild("PlayerGui")
const ClientSubSystems = script.Parent:WaitForChild("SubSystems")
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const ConfigsFolder = SharedFolder:WaitForChild("Configs")

-- Libraries --
const RenderConfig = require(ConfigsFolder:WaitForChild("RenderConfig"))
const CameraStore = require(ClientSubSystems:WaitForChild("Camera"):WaitForChild("CameraStore"))
const Night = require(ClientSubSystems:WaitForChild("Night"))

-- Configs --
const RENDER_GUI_NAME = RenderConfig.RendererScreenGuiName :: string
const UPDATE_INTERVAL = (1 / 30) :: number
const PITCH_OFFSET_SCALE = 0.7 :: number
const OFFSET_EPS = 0.004 :: number
const NIGHT_EPS = 0.015 :: number

-- Variables --
local Accumulator = UPDATE_INTERVAL :: number
local LastOffsetY = -2 :: number
local LastNight = -1 :: number
local Connection: RBXScriptConnection? = nil

-- Local Functions --

local function BuildSkySequence(): ColorSequence
	return ColorSequence.new({
		ColorSequenceKeypoint.new(0.00, Night.SkyColorAt(55)),
		ColorSequenceKeypoint.new(0.38, Night.SkyColorAt(12)),
		ColorSequenceKeypoint.new(0.50, Night.SkyColorAt(0)),
		ColorSequenceKeypoint.new(1.00, Night.SkyColorAt(-45)),
	})
end

-- Functions --
-- ============================================================================
-- 1. SKY BACKDROP INITIALIZATION
-- ============================================================================

const RenderGui = PlayerGui:WaitForChild(RENDER_GUI_NAME) :: ScreenGui
const SkyFrame = Instance.new("Frame")
SkyFrame.Name = "SkyGradient"
SkyFrame.Position = UDim2.fromScale(0, 0)
SkyFrame.Size = UDim2.fromScale(1, 1)
SkyFrame.BackgroundColor3 = Color3.new(1, 1, 1)
SkyFrame.BorderSizePixel = 0
SkyFrame.ZIndex = -1

const SkyGradient = Instance.new("UIGradient")
SkyGradient.Rotation = 90
SkyGradient.Parent = SkyFrame
SkyFrame.Parent = RenderGui

-- ============================================================================
-- 2. PACED SKY GRADIENT UPDATE LOOP
-- ============================================================================

Connection = RunService.RenderStepped:Connect(function(Dt: number)
	if not SkyFrame:IsDescendantOf(game) then
		if Connection then
			Connection:Disconnect()
		end
		return
	end

	Accumulator += Dt
	if Accumulator < UPDATE_INTERVAL then
		return
	end
	Accumulator = 0

	const NightNow = Night.GetFactor() :: number
	if math.abs(NightNow - LastNight) >= NIGHT_EPS then
		LastNight = NightNow
		SkyGradient.Color = BuildSkySequence()
	end

	const CamTable = CameraStore.GetCameraTable()
	if not CamTable then
		return
	end

	const LookY = CamTable.CameraCFrame.LookVector.Y :: number
	const OffsetY = math.clamp(LookY * PITCH_OFFSET_SCALE, -0.5, 0.5) :: number
	if math.abs(OffsetY - LastOffsetY) >= OFFSET_EPS then
		LastOffsetY = OffsetY
		SkyGradient.Offset = Vector2.new(0, OffsetY)
	end
end)
