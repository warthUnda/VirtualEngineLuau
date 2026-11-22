--!strict

-- Sky
-- gradient sky that sits behind the renderer's ImageLabel.
-- the renderer clears with alpha 0 now (BufferHelper + TileRasterizerMath), so anywhere no triangle
-- got drawn you just see this frame instead of a flat color.
-- it follows the camera: pitch slides the horizon up/down, roll tilts it, and the colors are
-- sampled by real elevation angle so looking up actually gets you toward the zenith blue.

-- Services --
const Players = game:GetService("Players")
const ReplicatedStorage = game:GetService("ReplicatedStorage")
const RunService = game:GetService("RunService")

-- Libraries --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const ConfigsFolder = SharedFolder:WaitForChild("Configs")
const RenderConfig = require(ConfigsFolder:WaitForChild("RenderConfig"))
const CameraStore = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Camera"):WaitForChild("CameraStore"))

-- Configs --
const RENDER_GUI_NAME = RenderConfig.RendererScreenGuiName :: string

-- colorsequence is capped at 20 keypoints, 16 is plenty for a smooth sky
const SAMPLE_COUNT = 16

-- the frame is 3 screen heights tall, so from its middle to its top edge is 1.5 screen heights
const FRAME_SCALE = 3
const HALF_EXTENT = FRAME_SCALE / 2

-- elevation in degrees (0 = horizon, 90 = straight up) -> color
-- below the horizon just fades to a grey haze, real geometry covers most of it anyway
const SkyStops: { { Elevation: number, Color: Color3 } } = {
	{ Elevation = -90, Color = Color3.fromRGB(96, 100, 110) },
	{ Elevation = -3, Color = Color3.fromRGB(150, 165, 185) },
	{ Elevation = 0, Color = Color3.fromRGB(190, 215, 240) },
	{ Elevation = 10, Color = Color3.fromRGB(150, 195, 240) },
	{ Elevation = 35, Color = Color3.fromRGB(95, 150, 230) },
	{ Elevation = 90, Color = Color3.fromRGB(40, 95, 205) },
}

-- Variables --
local LastLookY = 2 :: number -- impossible value so the first frame always builds
local LastFocalFrac = 0 :: number
local LastRotation = 0 :: number

-- Local Functions --

local function colorAtElevation(Degrees: number): Color3
	const First = SkyStops[1]
	if Degrees <= First.Elevation then
		return First.Color
	end

	for i = 2, #SkyStops do
		const Upper = SkyStops[i]
		if Degrees <= Upper.Elevation then
			const Lower = SkyStops[i - 1]
			const Alpha = (Degrees - Lower.Elevation) / (Upper.Elevation - Lower.Elevation)
			return Lower.Color:Lerp(Upper.Color, Alpha)
		end
	end

	return SkyStops[#SkyStops].Color
end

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
		Keys[i + 1] = ColorSequenceKeypoint.new(Time, colorAtElevation(Degrees))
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
SkyFrame.ZIndex = 0 -- the ViewportLabel is ZIndex 1, so this stays behind it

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

	if LookY == LastLookY and FocalFrac == LastFocalFrac and Rotation == LastRotation then
		return
	end

	LastLookY = LookY
	LastFocalFrac = FocalFrac
	LastRotation = Rotation

	SkyFrame.Rotation = Rotation
	SkyGradient.Color = buildSequence(LookY, FocalFrac)
end)