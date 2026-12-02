--!strict
--!native
--!optimize 2

--[=[
	@class NightConfig
	Tunables for the day/night cycle. Pure data: the logic that uses them lives in
	`Shared.SubSystems.Night`. Everything follows `Lighting.ClockTime`.
]=]

-- Configs --
export type SkyStop = { Elevation: number, Color: Color3 }

-- Tables --
local NightConfig = {}

-- Runtime switches
NightConfig.Enabled = true :: boolean

-- true = the day light comes from where the sun really is, so shading and shadows move with ClockTime.
-- false = the fixed RenderConfig.SunDirection by day.
NightConfig.FollowRealSun = true :: boolean

-- The sun lights the world from where it actually is, but never flatter than this (Y of the unit vector).
-- Keeps sunrise/sunset shadows from getting stupidly long.
NightConfig.SunMinLightHeight = 0.15 :: number

-- Automatic cycle (client side, only runs once StartCycle is called). 0 = off, ClockTime stays as you set it.
NightConfig.DayLengthSeconds = 100 :: number
NightConfig.StartClockTime = 14 :: number

-- Number of time-of-day keyframe slices used to precompute and interpolate planar shadows across 0..24h.
NightConfig.ShadowPrecomputeSlices = 24 :: number

-- Sun elevation (degrees) at which it counts as full night / full day, twilight is the blend between.
NightConfig.FullNightSunElevation = -6 :: number
NightConfig.FullDaySunElevation = 8 :: number

-- Night light terms before tinting.
NightConfig.NightAmbientStrength = 0.10 :: number
NightConfig.NightMoonStrength = 0.45 :: number
NightConfig.NightAmbientTint = Vector3.new(0.55, 0.70, 1.00) :: Vector3
NightConfig.NightMoonTint = Vector3.new(0.75, 0.85, 1.00) :: Vector3

-- The moon lights the world from where it actually is, but never flatter than this (Y of the unit vector).
NightConfig.MoonMinLightHeight = 0.2 :: number

-- Orange band on the horizon at dusk and dawn.
NightConfig.DuskColor = Color3.fromRGB(255, 130, 70) :: Color3
NightConfig.DuskStrength = 0.6 :: number
NightConfig.DuskSpreadDegrees = 14 :: number

-- Sky colour keyframes: elevation in degrees (0 = horizon, 90 = straight up) -> colour.
NightConfig.NightSkyStops = {
	{ Elevation = -90, Color = Color3.fromRGB(6, 8, 16) },
	{ Elevation = -3, Color = Color3.fromRGB(10, 14, 30) },
	{ Elevation = 0, Color = Color3.fromRGB(30, 42, 78) },
	{ Elevation = 10, Color = Color3.fromRGB(17, 26, 56) },
	{ Elevation = 35, Color = Color3.fromRGB(9, 14, 38) },
	{ Elevation = 90, Color = Color3.fromRGB(4, 7, 22) },
} :: { SkyStop }

NightConfig.DaySkyStops = {
	{ Elevation = -90, Color = Color3.fromRGB(96, 100, 110) },
	{ Elevation = -3, Color = Color3.fromRGB(150, 165, 185) },
	{ Elevation = 0, Color = Color3.fromRGB(190, 215, 240) },
	{ Elevation = 10, Color = Color3.fromRGB(150, 195, 240) },
	{ Elevation = 35, Color = Color3.fromRGB(95, 150, 230) },
	{ Elevation = 90, Color = Color3.fromRGB(40, 95, 205) },
} :: { SkyStop }

return NightConfig
