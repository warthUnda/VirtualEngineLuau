--!strict
--!native
--!optimize 2

-- Services --
const Players = game:GetService("Players") :: Players
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage
const RunService = game:GetService("RunService") :: RunService

-- Imports --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const ConfigsFolder = SharedFolder:WaitForChild("Configs")
const RenderConfig = require(ConfigsFolder:WaitForChild("RenderConfig"))
const CameraStore = require(SharedFolder:WaitForChild("SubSystems"):WaitForChild("Camera"):WaitForChild("CameraStore"))
const Night = require(SharedFolder:WaitForChild("SubSystems"):WaitForChild("Night"))

-- Settings --
const RENDER_GUI_NAME = RenderConfig.RendererScreenGuiName :: string
const SAMPLE_COUNT = 16 :: number
const FRAME_SCALE = 3 :: number
const HALF_EXTENT = (FRAME_SCALE / 2) :: number
const LOOK_EPS = 1e-3 :: number
const FOCAL_EPS = 1e-3 :: number
const ROT_EPS = 0.05 :: number
const NIGHT_EPS = 2e-3 :: number

-- Variables --
local LastLookY = 2 :: number
local LastFocalFrac = 0 :: number
local LastRotation = 0 :: number
local LastNight = -1 :: number
const Keys = table.create(SAMPLE_COUNT) :: { ColorSequenceKeypoint }

-- Functions --

local function buildSequence(LookY: number, FocalFrac: number): ColorSequence
	const Flat = math.sqrt(math.max(0, 1 - LookY * LookY)) :: number
	const FocalSq = FocalFrac * FocalFrac :: number
	for i = 0, SAMPLE_COUNT - 1 do
		const Time = i / (SAMPLE_COUNT - 1) :: number
		const Dist = HALF_EXTENT * (1 - 2 * Time) :: number
		const SinElev = (LookY * FocalFrac + Dist * Flat) / math.sqrt(FocalSq + Dist * Dist) :: number
		const Degrees = math.deg(math.asin(math.clamp(SinElev, -1, 1))) :: number
		Keys[i + 1] = ColorSequenceKeypoint.new(Time, Night.SkyColorAt(Degrees))
	end
	return ColorSequence.new(Keys)
end

-- Initialization --
const LocalPlayer = Players.LocalPlayer :: Player
const PlayerGui = LocalPlayer:WaitForChild("PlayerGui")
const RenderGui = PlayerGui:WaitForChild(RENDER_GUI_NAME) :: ScreenGui

const SkyFrame = Instance.new("Frame")
SkyFrame.Name = "SkyGradient"
SkyFrame.AnchorPoint = Vector2.new(0.5, 0.5)
SkyFrame.Position = UDim2.fromScale(0.5, 0.5)
SkyFrame.Size = UDim2.fromScale(FRAME_SCALE, FRAME_SCALE)
SkyFrame.BackgroundColor3 = Color3.new(1, 1, 1)
SkyFrame.BorderSizePixel = 0
SkyFrame.ZIndex = -1

const SkyGradient = Instance.new("UIGradient")
SkyGradient.Rotation = 90
SkyGradient.Parent = SkyFrame
SkyFrame.Parent = RenderGui

local Connection: RBXScriptConnection? = nil
Connection = RunService.RenderStepped:Connect(function()
	if not SkyFrame:IsDescendantOf(game) then
		if Connection then
			Connection:Disconnect()
		end
		return
	end

	const CamTable = CameraStore.GetCameraTable()
	if not CamTable then
		return
	end

	const CamCF = CamTable.CameraCFrame
	const LookY = CamCF.LookVector.Y
	const RightY = CamCF.RightVector.Y
	const UpY = CamCF.UpVector.Y
	const FocalFrac = 0.5 / math.tan(math.rad(CamTable.CameraFOV) * 0.5)

	local Rotation = LastRotation
	if RightY * RightY + UpY * UpY > 1e-6 then
		Rotation = math.deg(math.atan2(RightY, UpY))
	end

	const NightNow = Night.GetFactor()
	if
		math.abs(LookY - LastLookY) < LOOK_EPS
		and math.abs(FocalFrac - LastFocalFrac) < FOCAL_EPS
		and math.abs(Rotation - LastRotation) < ROT_EPS
		and math.abs(NightNow - LastNight) < NIGHT_EPS
	then
		return
	end

	LastLookY = LookY
	LastFocalFrac = FocalFrac
	LastRotation = Rotation
	LastNight = NightNow

	SkyFrame.Rotation = Rotation
	SkyGradient.Color = buildSequence(LookY, FocalFrac)
end)
