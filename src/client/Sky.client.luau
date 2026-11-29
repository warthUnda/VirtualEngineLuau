--!strict

-- Sky
-- gradient sky that sits behind the renderer's ImageLabel.
-- the renderer clears with alpha 0 now (BufferHelper + TileRasterizerMath), so anywhere no triangle
-- got drawn you just see this frame instead of a flat color.
-- it follows the camera: pitch slides the horizon up/down, roll tilts it, and the colors are
-- sampled by real elevation angle so looking up actually gets you toward the zenith blue.
-- the colours themselves come from Night.SkyColorAt, which blends day <-> night (and a dusk glow)
-- from Lighting.ClockTime, so the gradient is rebuilt whenever the time of day moves too.

-- Services --
const Players = game:GetService("Players")
const ReplicatedStorage = game:GetService("ReplicatedStorage")
const RunService = game:GetService("RunService")

-- Libraries --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const ConfigsFolder = SharedFolder:WaitForChild("Configs")
const RenderConfig = require(ConfigsFolder:WaitForChild("RenderConfig"))
const CameraStore = require(SharedFolder:WaitForChild("SubSystems"):WaitForChild("Camera"):WaitForChild("CameraStore"))
const Night = require(game:GetService("ReplicatedStorage"):WaitForChild("Shared"):WaitForChild("SubSystems"):WaitForChild("Night"))

-- Configs --
const RENDER_GUI_NAME = RenderConfig.RendererScreenGuiName :: string

-- colorsequence is capped at 20 keypoints, 16 is plenty for a smooth sky
const SAMPLE_COUNT = 16

-- the frame is 3 screen heights tall, so from its middle to its top edge is 1.5 screen heights
const FRAME_SCALE = 3
const HALF_EXTENT = FRAME_SCALE / 2

-- Variables --
local LastLookY = 2 :: number -- impossible value so the first frame always builds
local LastFocalFrac = 0 :: number
local LastRotation = 0 :: number
local LastNight = -1 :: number -- impossible value too

-- Local Functions --

-- walks down the frame's vertical axis and works out what elevation each point is looking at.
-- a ray going Dist screen-heights up from the middle of the screen is look * focal + up * dist,
-- and its world Y is LookY * focal + Dist * Flat (Flat = cos of the pitch), which gives the angle.
local function buildSequence(LookY: number, FocalFrac: number): ColorSequence
	const Flat = math.sqrt(math.max(0, 1 - LookY * LookY))
	const Keys = table.create(SAMPLE_COUNT) :: { ColorSequenceKeypoint }

	for i = 0, SAMPLE_COUNT - 1 do
		const Time = i / (SAMPLE_COUNT - 1)
		-- time 0 is the top of the frame, that's the sky side
		const Dist = HALF_EXTENT * (1 - 2 * Time)
		const SinElev = (LookY * FocalFrac + Dist * Flat) / math.sqrt(FocalFrac * FocalFrac + Dist * Dist)
		const Degrees = math.deg(math.asin(math.clamp(SinElev, -1, 1)))
		Keys[i + 1] = ColorSequenceKeypoint.new(Time, Night.SkyColorAt(Degrees))
	end

	return ColorSequence.new(Keys)
end

-- Setup --

const LocalPlayer = Players.LocalPlayer
const PlayerGui = LocalPlayer:WaitForChild("PlayerGui")

-- Main.client creates the renderer gui a bit after this script starts, so just wait for it
const RenderGui = PlayerGui:WaitForChild(RENDER_GUI_NAME) :: ScreenGui

const SkyFrame = Instance.new("Frame")
SkyFrame.Name = "SkyGradient"
SkyFrame.AnchorPoint = Vector2.new(0.5, 0.5)
SkyFrame.Position = UDim2.fromScale(0.5, 0.5)
SkyFrame.Size = UDim2.fromScale(FRAME_SCALE, FRAME_SCALE)
SkyFrame.BackgroundColor3 = Color3.new(1, 1, 1)
SkyFrame.BorderSizePixel = 0
SkyFrame.ZIndex = -1 -- was 0; the sun disc sits at 0 between the sky and the ViewportLabel (1)

const SkyGradient = Instance.new("UIGradient")
SkyGradient.Rotation = 90 -- top to bottom
SkyGradient.Parent = SkyFrame

SkyFrame.Parent = RenderGui

-- Update Loop --

local Connection: RBXScriptConnection? = nil
Connection = RunService.RenderStepped:Connect(function()
	-- renderer got destroyed, nothing to draw behind anymore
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

	-- focal length measured in screen heights, doesn't depend on the render resolution
	const FocalFrac = 0.5 / math.tan(math.rad(CamTable.CameraFOV) * 0.5)

	-- roll: tilt the frame so its "up" lines up with where world up lands on the screen.
	-- when you look straight up or down there's no roll to speak of, so keep the old one
	local Rotation = LastRotation
	if RightY * RightY + UpY * UpY > 1e-6 then
		Rotation = math.deg(math.atan2(RightY, UpY))
	end

	-- the time of day moves the colours, so that counts as a change too
	const NightNow = Night.GetFactor()

	if
		LookY == LastLookY
		and FocalFrac == LastFocalFrac
		and Rotation == LastRotation
		and NightNow == LastNight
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