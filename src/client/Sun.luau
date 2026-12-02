--!strict
--!native
--!optimize 2

--[=[
	@class Sun
	Lightweight native-UI sun renderer positioned behind `ViewportLabel` (`ZIndex = 0`)
	so software-rendered world geometry occludes the sun pixel-perfectly without
	`EditableImage` uploads, lens ghosts, screen glare, or per-frame BVH raycasts.
]=]

-- Services --
const Lighting = game:GetService("Lighting") :: Lighting
const Players = game:GetService("Players") :: Players
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")

-- Libraries --
const RenderConfig = require(SharedFolder:WaitForChild("Configs"):WaitForChild("RenderConfig"))
const SkyOcclusion = require(script.Parent:WaitForChild("SkyOcclusion"))

-- Configs --
const RENDER_GUI_NAME = RenderConfig.RendererScreenGuiName :: string
const SUN_ANGULAR_RADIUS = math.rad(2.5) :: number
const SUN_TAN_RADIUS = math.tan(SUN_ANGULAR_RADIUS) :: number
const HALO_SCALE = 2.4 :: number
const INV_HALO_SCALE = (1 / HALO_SCALE) :: number
const HALO_OPACITY = 0.28 :: number
const SET_FADE_START = 4 :: number
const SET_FADE_END = -4 :: number
const CLOCK_EPS = 1e-3 :: number
const POS_EPS = 1 :: number
const SIZE_EPS = 1 :: number
const COLOR_EPS = 0.01 :: number
const ALPHA_EPS = 0.01 :: number
const DAY_TINT_HIGH = Color3.fromRGB(255, 246, 225) :: Color3
const DAY_TINT_LOW = Color3.fromRGB(255, 145, 70) :: Color3
const WHITE_COLOR = Color3.new(1, 1, 1) :: Color3

export type Storage = SkyOcclusion.Storage

-- Variables --
local Gui: ScreenGui? = nil
local Halo: Frame? = nil
local Disc: Frame? = nil
local LastVisible: boolean? = nil
local LastClock = -1 :: number
local CachedSunVec = vector.create(0, 1, 0) :: vector
local CachedDayFactor = 1 :: number
local CachedWarmth = 0 :: number
local LastSunX = -1e9 :: number
local LastSunY = -1e9 :: number
local LastHaloDiam = -1 :: number
local LastWarmth = -1 :: number
local LastAlpha = -1 :: number

-- Tables --
local Sun = {}

-- Local Functions --

local function Smooth(T: number): number
	const Clamped = math.clamp(T, 0, 1) :: number
	return Clamped * Clamped * (3 - 2 * Clamped)
end

local function MakeCircleFrame(Name: string, ZIndex: number, Parent: Instance): Frame
	const Circle = Instance.new("Frame")
	Circle.Name = Name
	Circle.AnchorPoint = Vector2.new(0.5, 0.5)
	Circle.BackgroundColor3 = WHITE_COLOR
	Circle.BorderSizePixel = 0
	Circle.ZIndex = ZIndex
	const Corner = Instance.new("UICorner")
	Corner.CornerRadius = UDim.new(1, 0)
	Corner.Parent = Circle
	Circle.Parent = Parent
	return Circle
end

local function SetVisible(ActiveHalo: Frame, Value: boolean)
	if LastVisible == Value then
		return
	end
	LastVisible = Value
	ActiveHalo.Visible = Value
end

-- Functions --
-- ============================================================================
-- 1. SUN INITIALIZATION & FRAME STEP
-- ============================================================================

--[=[
	Builds the lightweight circular sun UI inside the renderer `ScreenGui`.
	Call once after `Renderer:Init()`.
]=]
function Sun.Initialize()
	if Halo ~= nil then
		return
	end

	const PlayerGui = Players.LocalPlayer:WaitForChild("PlayerGui") :: PlayerGui
	const RenderGui = PlayerGui:WaitForChild(RENDER_GUI_NAME, 5) :: ScreenGui?
	if RenderGui == nil then
		warn("[Sun] renderer gui not found, sun not created")
		return
	end

	Gui = RenderGui
	const HaloFrame = MakeCircleFrame("SunHalo", 0, RenderGui)
	HaloFrame.BackgroundTransparency = 1 - HALO_OPACITY
	HaloFrame.Visible = false

	const DiscFrame = MakeCircleFrame("SunDisc", 0, HaloFrame)
	DiscFrame.Position = UDim2.fromScale(0.5, 0.5)
	DiscFrame.Size = UDim2.fromScale(INV_HALO_SCALE, INV_HALO_SCALE)
	DiscFrame.BackgroundTransparency = 0

	Halo = HaloFrame
	Disc = DiscFrame
	LastVisible, LastSunX, LastSunY, LastHaloDiam, LastWarmth, LastAlpha = false, -1e9, -1e9, -1, -1, -1

	RenderGui.Destroying:Connect(function()
		Gui, Halo, Disc, LastVisible = nil, nil, nil, nil
	end)
end

--[=[
	Updates the sun screen position, size, and elevation tint once per frame after
	`Renderer:DrawFrame`, while keeping `SkyOcclusion` synchronized with the active storage.
	@param _dt number -- Frame delta time in seconds.
	@param RendererInstance SkyOcclusion.RendererLike -- Active renderer instance.
	@param Storage Storage -- Active ECS storage table.
	@param EntityCount number -- Active entity high-water count.
]=]
function Sun.Step(_dt: number, RendererInstance: SkyOcclusion.RendererLike, Storage: Storage, EntityCount: number)
	SkyOcclusion.Update(RendererInstance, Storage, EntityCount)

	const ActiveGui, ActiveHalo, ActiveDisc = Gui, Halo, Disc
	if ActiveGui == nil or ActiveHalo == nil or ActiveDisc == nil then
		return
	end

	const Clock = Lighting.ClockTime :: number
	if math.abs(Clock - LastClock) > CLOCK_EPS then
		LastClock = Clock
		const SunDir = Lighting:GetSunDirection()
		CachedSunVec = vector.create(SunDir.X, SunDir.Y, SunDir.Z)
		const ElevationDeg = math.deg(math.asin(math.clamp(SunDir.Y, -1, 1))) :: number
		CachedDayFactor = Smooth((ElevationDeg - SET_FADE_END) / (SET_FADE_START - SET_FADE_END))
		CachedWarmth = math.clamp(1 - ElevationDeg / 45, 0, 1) ^ 1.5
	end

	const DayFactor = CachedDayFactor :: number
	if DayFactor <= 0.01 then
		SetVisible(ActiveHalo, false)
		return
	end

	const SunVec = CachedSunVec
	const CamFrame = (RendererInstance :: any).CameraFrame
	local X: number, Y: number, Z: number, FocalFrac: number
	if CamFrame ~= nil and CamFrame.Height ~= nil and CamFrame.Height > 0 then
		X = vector.dot(SunVec, CamFrame.Right)
		Y = vector.dot(SunVec, CamFrame.Up)
		Z = vector.dot(SunVec, CamFrame.Look)
		FocalFrac = CamFrame.FocalLength / CamFrame.Height
	else
		const Camera = workspace.CurrentCamera
		if Camera == nil then
			return
		end
		const CamCF = Camera.CFrame
		const RightV, UpV, LookV = CamCF.RightVector, CamCF.UpVector, CamCF.LookVector
		X = SunVec.x * RightV.X + SunVec.y * RightV.Y + SunVec.z * RightV.Z
		Y = SunVec.x * UpV.X + SunVec.y * UpV.Y + SunVec.z * UpV.Z
		Z = SunVec.x * LookV.X + SunVec.y * LookV.Y + SunVec.z * LookV.Z
		FocalFrac = 0.5 / math.tan(math.rad(Camera.FieldOfView) * 0.5)
	end

	if Z <= 0.02 then
		SetVisible(ActiveHalo, false)
		return
	end

	const Size = ActiveGui.AbsoluteSize
	const ViewW, ViewH = Size.X, Size.Y
	const Scale = FocalFrac * ViewH
	const HaloDiam = math.max(4, math.floor(2 * SUN_TAN_RADIUS * Scale * HALO_SCALE + 0.5))
	const InvZ = 1 / Z
	const SunX = math.floor(ViewW * 0.5 + X * InvZ * Scale + 0.5)
	const SunY = math.floor(ViewH * 0.5 - Y * InvZ * Scale + 0.5)

	if SunX < -HaloDiam or SunX > ViewW + HaloDiam or SunY < -HaloDiam or SunY > ViewH + HaloDiam then
		SetVisible(ActiveHalo, false)
		return
	end

	SetVisible(ActiveHalo, true)

	if math.abs(SunX - LastSunX) >= POS_EPS or math.abs(SunY - LastSunY) >= POS_EPS then
		LastSunX, LastSunY = SunX, SunY
		ActiveHalo.Position = UDim2.fromOffset(SunX, SunY)
	end

	if math.abs(HaloDiam - LastHaloDiam) >= SIZE_EPS then
		LastHaloDiam = HaloDiam
		ActiveHalo.Size = UDim2.fromOffset(HaloDiam, HaloDiam)
	end

	const Warmth = CachedWarmth :: number
	if math.abs(Warmth - LastWarmth) >= COLOR_EPS then
		LastWarmth = Warmth
		const Tint = DAY_TINT_HIGH:Lerp(DAY_TINT_LOW, Warmth)
		ActiveHalo.BackgroundColor3 = Tint
		ActiveDisc.BackgroundColor3 = Tint:Lerp(WHITE_COLOR, 0.7)
	end

	if math.abs(DayFactor - LastAlpha) >= ALPHA_EPS then
		LastAlpha = DayFactor
		ActiveDisc.BackgroundTransparency = 1 - DayFactor
		ActiveHalo.BackgroundTransparency = 1 - HALO_OPACITY * DayFactor
	end
end

return Sun
