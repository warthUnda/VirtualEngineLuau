--!strict
--!optimize 2

--[=[
	@class Night
	Day/night logic for the software renderer. All tunables come from `NightConfig`.

	Everything follows `Lighting.ClockTime`:
	  * `RenderEntityStageHelper` gets the light direction + per-channel light colours (`WriteLight`)
	  * `Sky` gets the sky colour for any elevation (`SkyColorAt`), blended day <-> night with a dusk glow
	  * `NightSky` (moon + stars) reads `GetFactor`

	`GetFactor` is 0 in full day and 1 in full night, with a smooth twilight in between.
	Set `NightConfig.DayLengthSeconds = 0` to stop the automatic cycle and drive `Lighting.ClockTime` yourself.
]=]

-- Services --
const Lighting = game:GetService("Lighting") :: Lighting
const Players = game:GetService("Players") :: Players
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage
const RunService = game:GetService("RunService") :: RunService

-- Libraries --
const RenderConfig = require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Configs"):WaitForChild("RenderConfig"))
const ClientGameplay = (Players.LocalPlayer :: Player):WaitForChild("PlayerScripts"):WaitForChild("ClientGameplay")
const NightConfig = require(ClientGameplay:WaitForChild("Configs"):WaitForChild("NightConfig"))

export type SkyStop = NightConfig.SkyStop

-- Variables --
local LastClock = -1 :: number
local Factor = 0 :: number
local LightSunVec = vector.create(0, 1, 0)
local AmbR, AmbG, AmbB = 0.3 :: number, 0.3 :: number, 0.3 :: number
local DirR, DirG, DirB = 0.7 :: number, 0.7 :: number, 0.7 :: number
local CycleConnection: RBXScriptConnection? = nil

-- Tables --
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

	const FullNight = NightConfig.FullNightSunElevation
	const FullDay = NightConfig.FullDaySunElevation
	const NightAmbientStrength = NightConfig.NightAmbientStrength
	const NightMoonStrength = NightConfig.NightMoonStrength
	const AmbientTint = NightConfig.NightAmbientTint
	const MoonTint = NightConfig.NightMoonTint

	const Sun = Lighting:GetSunDirection()
	if NightConfig.Enabled then
		const Elevation = math.deg(math.asin(math.clamp(Sun.Y, -1, 1)))
		Factor = 1 - smooth((Elevation - FullNight) / (FullDay - FullNight))
	else
		Factor = 0
	end

	-- direction: the sun by day (real one, or the fixed one), the real moon at night
	local DayLight = RenderConfig.SunDirection :: Vector3
	if NightConfig.FollowRealSun then
		DayLight = Vector3.new(Sun.X, math.max(Sun.Y, NightConfig.SunMinLightHeight), Sun.Z).Unit
	end
	const Moon = Lighting:GetMoonDirection()
	const MoonLight = Vector3.new(Moon.X, math.max(Moon.Y, NightConfig.MoonMinLightHeight), Moon.Z).Unit
	const Blended = DayLight:Lerp(MoonLight, Factor)
	const Unit = if Blended.Magnitude > 1e-3 then Blended.Unit else MoonLight
	LightSunVec = vector.create(Unit.X, Unit.Y, Unit.Z)

	-- colours: light per channel is  Base * (Ambient + Direct * N.L)
	const DayAmbient = RenderConfig.AmbientLight :: number
	const DayDirect = 1 - DayAmbient
	AmbR = lerp(DayAmbient, math.clamp(AmbientTint.X * NightAmbientStrength, 0, 1), Factor)
	AmbG = lerp(DayAmbient, math.clamp(AmbientTint.Y * NightAmbientStrength, 0, 1), Factor)
	AmbB = lerp(DayAmbient, math.clamp(AmbientTint.Z * NightAmbientStrength, 0, 1), Factor)
	-- direct is clamped so Ambient + Direct <= 1, the pixel packer doesn't clamp
	DirR = math.min(lerp(DayDirect, math.clamp(MoonTint.X * NightMoonStrength, 0, 1), Factor), 1 - AmbR)
	DirG = math.min(lerp(DayDirect, math.clamp(MoonTint.Y * NightMoonStrength, 0, 1), Factor), 1 - AmbG)
	DirB = math.min(lerp(DayDirect, math.clamp(MoonTint.Z * NightMoonStrength, 0, 1), Factor), 1 - AmbB)
end

-- Functions --

--[=[
	0 in full day, 1 in full night.

	@return number -- Night factor.
]=]
function Night.GetFactor(): number
	refresh()
	return Factor
end

--[=[
	Sky colour for an elevation in degrees, blended for the time of day.

	@param Degrees number -- Elevation in degrees (0 = horizon, 90 = straight up).
	@return Color3 -- Sky colour.
]=]
function Night.SkyColorAt(Degrees: number): Color3
	refresh()
	local Color = sampleStops(NightConfig.DaySkyStops, Degrees)
	if Factor > 0 then
		Color = Color:Lerp(sampleStops(NightConfig.NightSkyStops, Degrees), Factor)
	end

	-- strongest halfway through the transition
	const Twilight = 4 * Factor * (1 - Factor)
	if Twilight > 0.01 then
		const Spread = Degrees / NightConfig.DuskSpreadDegrees
		Color = Color:Lerp(NightConfig.DuskColor, math.exp(-Spread * Spread) * Twilight * NightConfig.DuskStrength)
	end
	return Color
end

--[=[
	Writes this frame's lighting into the renderer's CameraFrame. That frame is what goes to the
	worker Actors, so they light the same way without touching `Lighting` themselves.
	Controller only (`SyncCameraCache` calls it).

	@param Frame any -- Renderer `CameraFrame` table.
]=]
function Night.WriteLight(Frame: any): number
	refresh()
	Frame.SunVec = LightSunVec
	Frame.AmbR, Frame.AmbG, Frame.AmbB = AmbR, AmbG, AmbB
	Frame.DirR, Frame.DirG, Frame.DirB = DirR, DirG, DirB
	return LastClock
end

--[=[
	Starts advancing `Lighting.ClockTime` on this client. Safe to call twice.
	Does nothing if `NightConfig.DayLengthSeconds` is 0.
]=]
function Night.StartCycle()
	if NightConfig.DayLengthSeconds <= 0 or CycleConnection ~= nil then
		return
	end
	Lighting.ClockTime = NightConfig.StartClockTime
	CycleConnection = RunService.Heartbeat:Connect(function(Dt: number)
		const DayLength = NightConfig.DayLengthSeconds
		if DayLength <= 0 then
			return
		end
		Lighting.ClockTime = (Lighting.ClockTime + Dt * 24 / DayLength) % 24
	end)
end

return Night
