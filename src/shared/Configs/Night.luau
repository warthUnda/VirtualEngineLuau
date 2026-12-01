--!strict

--[=[
	@class Night
	Day/night for the software renderer. Lives next to RenderConfig (Shared/Configs/Night.luau).

	Everything follows Lighting.ClockTime:
	  * RenderEntityStageHelper gets the light direction + per-channel light colours (WriteLight)
	  * Sky gets the sky colour for any elevation (SkyColorAt), blended day <-> night with a dusk glow
	  * NightSky (moon + stars) reads GetFactor()

	GetFactor() is 0 in full day and 1 in full night, with a smooth twilight in between.
	Set DAY_LENGTH_SECONDS = 0 to stop the automatic cycle and drive Lighting.ClockTime yourself.
]=]

-- Services --
const Lighting = game:GetService("Lighting")
const RunService = game:GetService("RunService")

-- Libraries --
const ConfigsFolder = script.Parent :: Instance
const RenderConfig = require(ConfigsFolder:WaitForChild("RenderConfig"))

-- Tunables --
const ENABLED = true :: boolean

-- true = the day light comes from where the sun really is, so shading and shadows move with ClockTime.
-- false = the old fixed RenderConfig.SunDirection by day
const FOLLOW_REAL_SUN = true :: boolean

-- the sun lights the world from where it actually is, but never flatter than this (Y of the unit vector).
-- keeps sunrise/sunset shadows from getting stupidly long
const SUN_MIN_LIGHT_HEIGHT = 0.15 :: number

-- automatic cycle (client side, only runs once StartCycle is called). 0 = off, ClockTime stays as you set it.
const DAY_LENGTH_SECONDS = 600 :: number
const START_CLOCK_TIME = 14 :: number

-- sun elevation (degrees) at which it counts as full night / full day, twilight is the blend between
const FULL_NIGHT_SUN_ELEVATION = -6 :: number
const FULL_DAY_SUN_ELEVATION = 8 :: number

-- night light terms before tinting
const NIGHT_AMBIENT_STRENGTH = 0.10 :: number
const NIGHT_MOON_STRENGTH = 0.45 :: number
const NIGHT_AMBIENT_TINT = Vector3.new(0.55, 0.70, 1.00) :: Vector3
const NIGHT_MOON_TINT = Vector3.new(0.75, 0.85, 1.00) :: Vector3

-- the moon lights the world from where it actually is, but never flatter than this (Y of the unit vector)
const MOON_MIN_LIGHT_HEIGHT = 0.2 :: number

-- orange band on the horizon at dusk and dawn
const DUSK_COLOR = Color3.fromRGB(255, 130, 70)
const DUSK_STRENGTH = 0.6 :: number
const DUSK_SPREAD_DEGREES = 14 :: number

export type SkyStop = { Elevation: number, Color: Color3 }

-- elevation in degrees (0 = horizon, 90 = straight up) -> colour
const NightSkyStops: { SkyStop } = {
	{ Elevation = -90, Color = Color3.fromRGB(6, 8, 16) },
	{ Elevation = -3, Color = Color3.fromRGB(10, 14, 30) },
	{ Elevation = 0, Color = Color3.fromRGB(30, 42, 78) },
	{ Elevation = 10, Color = Color3.fromRGB(17, 26, 56) },
	{ Elevation = 35, Color = Color3.fromRGB(9, 14, 38) },
	{ Elevation = 90, Color = Color3.fromRGB(4, 7, 22) },
}

const DaySkyStops: { SkyStop } = {
	{ Elevation = -90, Color = Color3.fromRGB(96, 100, 110) },
	{ Elevation = -3, Color = Color3.fromRGB(150, 165, 185) },
	{ Elevation = 0, Color = Color3.fromRGB(190, 215, 240) },
	{ Elevation = 10, Color = Color3.fromRGB(150, 195, 240) },
	{ Elevation = 35, Color = Color3.fromRGB(95, 150, 230) },
	{ Elevation = 90, Color = Color3.fromRGB(40, 95, 205) },
}

-- Variables --
local LastClock = -1 :: number
local Factor = 0 :: number
local LightSunVec = vector.create(0, 1, 0)
local AmbR, AmbG, AmbB = 0.3 :: number, 0.3 :: number, 0.3 :: number
local DirR, DirG, DirB = 0.7 :: number, 0.7 :: number, 0.7 :: number
local CycleConnection: RBXScriptConnection? = nil

local Night = {}

-- Local Functions --

local function smooth(T: number): number
	const C = math.clamp(T, 0, 1)
	return C * C * (3 - 2 * C)
end

local function lerp(A: number, B: number, T: number): number
	return A + (B - A) * T
end

local function sampleStops(Stops: { SkyStop }, Degrees: number): Color3
	const First = Stops[1]
	if Degrees <= First.Elevation then
		return First.Color
	end
	for i = 2, #Stops do
		const Upper = Stops[i]
		if Degrees <= Upper.Elevation then
			const Lower = Stops[i - 1]
			return Lower.Color:Lerp(Upper.Color, (Degrees - Lower.Elevation) / (Upper.Elevation - Lower.Elevation))
		end
	end
	return Stops[#Stops].Color
end

-- redoes everything that depends on the time of day, but only when ClockTime actually changed
local function refresh()
	const Clock = Lighting.ClockTime
	if Clock == LastClock then
		return
	end
	LastClock = Clock

	const Sun = Lighting:GetSunDirection()
	if ENABLED then
		const Elevation = math.deg(math.asin(math.clamp(Sun.Y, -1, 1)))
		Factor = 1
			- smooth((Elevation - FULL_NIGHT_SUN_ELEVATION) / (FULL_DAY_SUN_ELEVATION - FULL_NIGHT_SUN_ELEVATION))
	else
		Factor = 0
	end

	-- direction: the sun by day (real one, or the old fixed one), the real moon at night
	local DayLight = RenderConfig.SunDirection :: Vector3
	if FOLLOW_REAL_SUN then
		DayLight = Vector3.new(Sun.X, math.max(Sun.Y, SUN_MIN_LIGHT_HEIGHT), Sun.Z).Unit
	end
	const Moon = Lighting:GetMoonDirection()
	const MoonLight = Vector3.new(Moon.X, math.max(Moon.Y, MOON_MIN_LIGHT_HEIGHT), Moon.Z).Unit
	const Blended = DayLight:Lerp(MoonLight, Factor)
	const Unit = if Blended.Magnitude > 1e-3 then Blended.Unit else MoonLight
	LightSunVec = vector.create(Unit.X, Unit.Y, Unit.Z)

	-- colours: light per channel is  Base * (Ambient + Direct * N.L)
	const DayAmbient = RenderConfig.AmbientLight :: number
	const DayDirect = 1 - DayAmbient
	AmbR = lerp(DayAmbient, math.clamp(NIGHT_AMBIENT_TINT.X * NIGHT_AMBIENT_STRENGTH, 0, 1), Factor)
	AmbG = lerp(DayAmbient, math.clamp(NIGHT_AMBIENT_TINT.Y * NIGHT_AMBIENT_STRENGTH, 0, 1), Factor)
	AmbB = lerp(DayAmbient, math.clamp(NIGHT_AMBIENT_TINT.Z * NIGHT_AMBIENT_STRENGTH, 0, 1), Factor)
	-- direct is clamped so Ambient + Direct <= 1, the pixel packer doesn't clamp
	DirR = math.min(lerp(DayDirect, math.clamp(NIGHT_MOON_TINT.X * NIGHT_MOON_STRENGTH, 0, 1), Factor), 1 - AmbR)
	DirG = math.min(lerp(DayDirect, math.clamp(NIGHT_MOON_TINT.Y * NIGHT_MOON_STRENGTH, 0, 1), Factor), 1 - AmbG)
	DirB = math.min(lerp(DayDirect, math.clamp(NIGHT_MOON_TINT.Z * NIGHT_MOON_STRENGTH, 0, 1), Factor), 1 - AmbB)
end

-- Functions --

--[=[
	0 in full day, 1 in full night.
]=]
function Night.GetFactor(): number
	refresh()
	return Factor
end

--[=[
	Sky colour for an elevation in degrees, blended for the time of day.
]=]
function Night.SkyColorAt(Degrees: number): Color3
	refresh()
	local Color = sampleStops(DaySkyStops, Degrees)
	if Factor > 0 then
		Color = Color:Lerp(sampleStops(NightSkyStops, Degrees), Factor)
	end

	-- strongest halfway through the transition
	const Twilight = 4 * Factor * (1 - Factor)
	if Twilight > 0.01 then
		const Spread = Degrees / DUSK_SPREAD_DEGREES
		Color = Color:Lerp(DUSK_COLOR, math.exp(-Spread * Spread) * Twilight * DUSK_STRENGTH)
	end
	return Color
end

--[=[
	Writes this frame's lighting into the renderer's CameraFrame. That frame is what goes to the
	worker Actors, so they light the same way without touching Lighting themselves.
	Controller only (SyncCameraCache calls it).
]=]
function Night.WriteLight(Frame: any)
	refresh()
	Frame.SunVec = LightSunVec
	Frame.AmbR, Frame.AmbG, Frame.AmbB = AmbR, AmbG, AmbB
	Frame.DirR, Frame.DirG, Frame.DirB = DirR, DirG, DirB
end

--[=[
	Starts advancing Lighting.ClockTime on this client. Safe to call twice. Does nothing if DAY_LENGTH_SECONDS is 0.
]=]
function Night.StartCycle()
	if DAY_LENGTH_SECONDS <= 0 or CycleConnection ~= nil then
		return
	end
	Lighting.ClockTime = START_CLOCK_TIME
	CycleConnection = RunService.Heartbeat:Connect(function(Dt: number)
		Lighting.ClockTime = (Lighting.ClockTime + Dt * 24 / DAY_LENGTH_SECONDS) % 24
	end)
end

return Night
