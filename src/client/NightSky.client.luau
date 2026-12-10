--!strict
--!optimize 2

--[=[
	@class NightSky
	Lightweight native-UI moon and static starfield rendered at `ZIndex = 0` behind
	`ViewportLabel`. Avoids `EditableImage` texture generation, per-frame BVH occlusion
	raycasts, and star twinkle transparency churn while driving `Night.StartCycle()`.
]=]

-- Services --
const Lighting = game:GetService("Lighting") :: Lighting
const Players = game:GetService("Players") :: Players
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage
const RunService = game:GetService("RunService") :: RunService

-- Static References --
const LocalPlayer = Players.LocalPlayer :: Player
const ClientFolder = script.Parent
const ClientSubSystems = ClientFolder:WaitForChild("SubSystems")
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")

-- Libraries --
const RenderConfig = require(SharedFolder:WaitForChild("Configs"):WaitForChild("RenderConfig"))
const CameraStore = require(ClientSubSystems:WaitForChild("Camera"):WaitForChild("CameraStore"))
const Night = require(ClientSubSystems:WaitForChild("Night"))

-- Configs --
const RENDER_GUI_NAME = RenderConfig.RendererScreenGuiName :: string
const UPDATE_INTERVAL = (1 / 30) :: number
const STAR_COUNT = 36 :: number
const STAR_MIN_Y = 0.04 :: number
const STARS_FADE_IN_FROM, STARS_FADE_IN_RANGE = 0.35 :: number, 0.5 :: number
const TAN_MOON_RADIUS = math.tan(math.rad(3.6)) :: number
const MOON_HALO_SCALE = 2.2 :: number
const INV_MOON_HALO_SCALE = (1 / MOON_HALO_SCALE) :: number
const MOON_HALO_OPACITY = 0.22 :: number
const MOON_SET_FADE_START, MOON_SET_FADE_END = 6 :: number, -3 :: number
const CLOCK_EPS, ORIENT_DOT_EPS, STAR_FACTOR_EPS = 1e-3 :: number, 0.99995 :: number, 0.02 :: number
const WARM_MOON_TINT = Color3.fromRGB(255, 224, 180) :: Color3
const COOL_MOON_TINT = Color3.fromRGB(228, 234, 255) :: Color3
const MOON_HALO_COLOR = Color3.fromRGB(170, 195, 255) :: Color3

type StarEntry = { Dir: vector, Base: number, Label: Frame, Shown: boolean, LastX: number, LastY: number }

-- Variables --
local Accumulator: number = UPDATE_INTERVAL
local AllHidden: boolean, MoonShown: boolean = true, false
local LastClock: number, CachedMoonElevation: number, CachedMoonFade: number = -1, -90, 0
local CachedMoonVec = vector.create(0, -1, 0) :: vector
local LastMoonX: number, LastMoonY: number, LastMoonDiam: number = -1e9, -1e9, -1
local LastMoonColorT: number, LastMoonAlpha: number, LastStarFactor: number = -1, -1, -1
local LastCamLook: vector, LastCamRight: vector = vector.zero, vector.zero
local LastViewW: number, LastViewH: number, LastFov: number = -1, -1, -1

-- Tables --
const Stars: { StarEntry } = table.create(STAR_COUNT)

-- Local Functions --

local function Smooth(T: number): number
	const Clamped = math.clamp(T, 0, 1) :: number
	return Clamped * Clamped * (3 - 2 * Clamped)
end

local function MakeCircleFrame(Name: string, Color: Color3, Parent: Instance): Frame
	const Circle = Instance.new("Frame")
	Circle.Name, Circle.AnchorPoint = Name, Vector2.new(0.5, 0.5)
	Circle.BackgroundColor3, Circle.BorderSizePixel, Circle.ZIndex = Color, 0, 0
	const Corner = Instance.new("UICorner")
	Corner.CornerRadius = UDim.new(1, 0)
	Corner.Parent = Circle
	Circle.Parent = Parent
	return Circle
end

local function SetMoonVisible(ActiveMoonHalo: Frame, Value: boolean)
	if MoonShown == Value then
		return
	end
	MoonShown = Value
	ActiveMoonHalo.Visible = Value
end

local function HideStars()
	for i = 1, STAR_COUNT do
		const Star = Stars[i]
		if Star.Shown then
			Star.Label.Visible, Star.Shown = false, false
		end
	end
end

local function HideEverything(ActiveMoonHalo: Frame)
	if AllHidden then
		return
	end
	AllHidden = true
	SetMoonVisible(ActiveMoonHalo, false)
	HideStars()
end

local function UpdateMoon(
	ActiveMoonHalo: Frame,
	ActiveMoonDisc: Frame,
	Factor: number,
	ScreenCX: number,
	ScreenCY: number,
	ViewW: number,
	ViewH: number,
	Scale: number,
	RightV: vector,
	UpV: vector,
	LookV: vector
)
	const MoonZ = vector.dot(CachedMoonVec, LookV) :: number
	if MoonZ <= 0.02 or CachedMoonFade <= 0.01 then
		SetMoonVisible(ActiveMoonHalo, false)
		return
	end

	const InvMoonZ = 1 / MoonZ
	const MoonDiam = math.max(6, math.floor(2 * TAN_MOON_RADIUS * Scale * MOON_HALO_SCALE + 0.5))
	const MoonX = math.floor(ScreenCX + vector.dot(CachedMoonVec, RightV) * InvMoonZ * Scale + 0.5)
	const MoonY = math.floor(ScreenCY - vector.dot(CachedMoonVec, UpV) * InvMoonZ * Scale + 0.5)
	if MoonX < -MoonDiam or MoonX > ViewW + MoonDiam or MoonY < -MoonDiam or MoonY > ViewH + MoonDiam then
		SetMoonVisible(ActiveMoonHalo, false)
		return
	end

	SetMoonVisible(ActiveMoonHalo, true)
	if math.abs(MoonX - LastMoonX) >= 1 or math.abs(MoonY - LastMoonY) >= 1 then
		LastMoonX, LastMoonY = MoonX, MoonY
		ActiveMoonHalo.Position = UDim2.fromOffset(MoonX, MoonY)
	end
	if math.abs(MoonDiam - LastMoonDiam) >= 1 then
		LastMoonDiam = MoonDiam
		ActiveMoonHalo.Size = UDim2.fromOffset(MoonDiam, MoonDiam)
	end
	const ColorT = math.clamp(CachedMoonElevation / 25, 0, 1)
	if math.abs(ColorT - LastMoonColorT) >= 0.02 then
		LastMoonColorT = ColorT
		ActiveMoonDisc.BackgroundColor3 = WARM_MOON_TINT:Lerp(COOL_MOON_TINT, ColorT)
	end
	const Strength = Smooth(Factor) * CachedMoonFade
	if math.abs(Strength - LastMoonAlpha) >= 0.01 then
		LastMoonAlpha = Strength
		ActiveMoonDisc.BackgroundTransparency = 1 - Strength
		ActiveMoonHalo.BackgroundTransparency = 1 - MOON_HALO_OPACITY * Strength
	end
end

-- Functions --
-- ============================================================================
-- 1. MOON, STARFIELD & CYCLE INITIALIZATION
-- ============================================================================

const RenderGui = LocalPlayer:WaitForChild("PlayerGui"):WaitForChild(RENDER_GUI_NAME) :: ScreenGui
const MoonHalo = MakeCircleFrame("MoonHalo", MOON_HALO_COLOR, RenderGui)
MoonHalo.BackgroundTransparency, MoonHalo.Visible = 1 - MOON_HALO_OPACITY, false

const MoonDisc = MakeCircleFrame("MoonDisc", COOL_MOON_TINT, MoonHalo)
MoonDisc.Position, MoonDisc.Size = UDim2.fromScale(0.5, 0.5), UDim2.fromScale(INV_MOON_HALO_SCALE, INV_MOON_HALO_SCALE)
MoonDisc.BackgroundTransparency = 0

const Rng = Random.new(1337)
while #Stars < STAR_COUNT do
	const Y, Theta = Rng:NextNumber(STAR_MIN_Y, 1) :: number, Rng:NextNumber(0, math.tau) :: number
	const Flat = math.sqrt(math.max(0, 1 - Y * Y))
	const Base, Pick = 0.35 + (Rng:NextNumber() ^ 2) * 0.65, Rng:NextNumber()
	const StarSize = if Base > 0.85 then 3 elseif Base > 0.55 then 2 else 1
	const StarColor = if Pick < 0.2
		then Color3.fromRGB(255, 225, 190)
		elseif Pick < 0.45 then Color3.fromRGB(190, 210, 255)
		else Color3.fromRGB(255, 255, 255)

	const Label = Instance.new("Frame")
	Label.Name, Label.AnchorPoint, Label.Size = "Star", Vector2.new(0.5, 0.5), UDim2.fromOffset(StarSize, StarSize)
	Label.BackgroundColor3, Label.BackgroundTransparency, Label.BorderSizePixel = StarColor, 1, 0
	Label.ZIndex, Label.Visible, Label.Parent = 0, false, RenderGui

	table.insert(Stars, {
		Dir = vector.create(Flat * math.cos(Theta), Y, Flat * math.sin(Theta)),
		Base = Base, Label = Label, Shown = false, LastX = -99999, LastY = -99999,
	})
end

Night.StartCycle()

-- ============================================================================
-- 2. PACED NIGHT SKY UPDATE LOOP
-- ============================================================================

const Connection = RunService.RenderStepped:Connect(function(Dt: number)
	if MoonHalo.Parent == nil then
		return
	end
	Accumulator += Dt
	if Accumulator < UPDATE_INTERVAL then
		return
	end
	Accumulator = 0

	const Factor = Night.GetFactor() :: number
	if Factor <= 0.01 then
		HideEverything(MoonHalo)
		return
	end
	AllHidden = false

	const CamTable = CameraStore.GetCameraTable()
	const FallbackCam = workspace.CurrentCamera
	const CamCF: CFrame? = if CamTable then CamTable.CameraCFrame elseif FallbackCam then FallbackCam.CFrame else nil
	const CamFov: number? = if CamTable then CamTable.CameraFOV elseif FallbackCam then FallbackCam.FieldOfView else nil
	if CamCF == nil or CamFov == nil then
		return
	end

	const Size = RenderGui.AbsoluteSize
	const ViewW, ViewH = Size.X, Size.Y
	const ScreenCX, ScreenCY = ViewW * 0.5, ViewH * 0.5
	const Scale = (0.5 / math.tan(math.rad(CamFov) * 0.5)) * ViewH
	const Right, Up, Look = CamCF.RightVector, CamCF.UpVector, CamCF.LookVector
	const RightV, UpV, LookV =
		vector.create(Right.X, Right.Y, Right.Z),
		vector.create(Up.X, Up.Y, Up.Z),
		vector.create(Look.X, Look.Y, Look.Z)

	const Clock = Lighting.ClockTime :: number
	if math.abs(Clock - LastClock) > CLOCK_EPS then
		LastClock = Clock
		const MoonDir = Lighting:GetMoonDirection()
		CachedMoonVec = vector.create(MoonDir.X, MoonDir.Y, MoonDir.Z)
		CachedMoonElevation = math.deg(math.asin(math.clamp(MoonDir.Y, -1, 1)))
		CachedMoonFade = Smooth((CachedMoonElevation - MOON_SET_FADE_END) / (MOON_SET_FADE_START - MOON_SET_FADE_END))
	end

	UpdateMoon(MoonHalo, MoonDisc, Factor, ScreenCX, ScreenCY, ViewW, ViewH, Scale, RightV, UpV, LookV)

	const StarFactor = Smooth((Factor - STARS_FADE_IN_FROM) / STARS_FADE_IN_RANGE)
	if StarFactor <= 0.01 then
		if LastStarFactor > 0 then
			LastStarFactor = 0
			HideStars()
		end
		return
	end

	const AlphaDirty = math.abs(StarFactor - LastStarFactor) >= STAR_FACTOR_EPS
	const CamDirty = vector.dot(LookV, LastCamLook) < ORIENT_DOT_EPS
		or vector.dot(RightV, LastCamRight) < ORIENT_DOT_EPS
		or ViewW ~= LastViewW
		or ViewH ~= LastViewH
		or math.abs(CamFov - LastFov) > 0.05
	if not CamDirty and not AlphaDirty then
		return
	end

	LastCamLook, LastCamRight = LookV, RightV
	LastViewW, LastViewH, LastFov = ViewW, ViewH, CamFov
	if AlphaDirty then
		LastStarFactor = StarFactor
	end

	for i = 1, STAR_COUNT do
		const Star = Stars[i]
		const Dir = Star.Dir
		const Z = vector.dot(Dir, LookV) :: number
		const Label = Star.Label
		if Z <= 0.02 then
			if Star.Shown then
				Label.Visible, Star.Shown = false, false
			end
			continue
		end
		const InvZ = 1 / Z
		const PxX = math.floor(ScreenCX + vector.dot(Dir, RightV) * InvZ * Scale + 0.5)
		const PxY = math.floor(ScreenCY - vector.dot(Dir, UpV) * InvZ * Scale + 0.5)
		if PxX < -4 or PxX > ViewW + 4 or PxY < -4 or PxY > ViewH + 4 then
			if Star.Shown then
				Label.Visible, Star.Shown = false, false
			end
			continue
		end
		if PxX ~= Star.LastX or PxY ~= Star.LastY then
			Star.LastX, Star.LastY = PxX, PxY
			Label.Position = UDim2.fromOffset(PxX, PxY)
		end
		if AlphaDirty or not Star.Shown then
			Label.BackgroundTransparency = 1 - StarFactor * Star.Base
		end
		if not Star.Shown then
			Label.Visible, Star.Shown = true, true
		end
	end
end)

RenderGui.Destroying:Connect(function()
	Connection:Disconnect()
end)
