--!strict

-- NightSky
-- moon + stars, drawn behind the renderer's ImageLabel exactly like the sun disc and the sky gradient.
--  * ZIndex: Sky = -1, these = 0, ViewportLabel = 1
--  * the moon follows Lighting:GetMoonDirection(), so it follows Lighting.ClockTime like the sun
--  * the moon asks SkyOcclusion how much of it the camera can see and fades out when it's blocked,
--    same idea as the sun (Sun.Step keeps SkyOcclusion fed every frame)
--  * everything fades in with Night.GetFactor(), stars a bit later than the moon so dusk isn't instantly starry
--  * also starts the day/night cycle (Night.StartCycle). Put this next to Sky.client in the client folder.

-- Services --
const AssetService = game:GetService("AssetService")
const Lighting = game:GetService("Lighting")
const Players = game:GetService("Players")
const ReplicatedStorage = game:GetService("ReplicatedStorage")
const RunService = game:GetService("RunService")

-- Libraries --
const ConfigsFolder = ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Configs")
const RenderConfig = require(ConfigsFolder:WaitForChild("RenderConfig"))
const Night = require(game:GetService("ReplicatedStorage"):WaitForChild("Shared"):WaitForChild("SubSystems"):WaitForChild("Night"))
const SkyOcclusion = require(script.Parent:WaitForChild("SkyOcclusion"))

-- Configs --
const RENDER_GUI_NAME = RenderConfig.RendererScreenGuiName :: string

const STAR_COUNT = 140
const STAR_MIN_Y = -0.05 -- no point in stars well below the horizon
const STAR_SPIN = 0.25 -- fraction of a full turn the star field makes over a whole day
const STARS_FADE_IN_FROM = 0.35 -- night factor where the first stars appear
const STARS_FADE_IN_RANGE = 0.5

const MOON_ANGULAR_RADIUS = math.rad(4) -- bigger than the real one on purpose, the sun uses 2.5
const MOON_GLOW_SCALE = 12 -- in disc diameters
const MOON_GLOW_STRENGTH = 0.35
const MOON_SET_FADE_START = 6 -- degrees of elevation where it starts fading near the horizon
const MOON_SET_FADE_END = -3
const MOON_FADE_SPEED = 12 -- how fast it fades when something blocks it, same as the sun

const DISC_PIXELS = 128
const GLOW_PIXELS = 128
const CRATER_COUNT = 14

-- Local Functions --

local function smooth(T: number): number
	const C = math.clamp(T, 0, 1)
	return C * C * (3 - 2 * C)
end

local function hash(X: number, Y: number): number
	const N = math.sin(X * 127.1 + Y * 311.7) * 43758.5453
	return N - math.floor(N)
end

local function valueNoise(X: number, Y: number): number
	const IX, IY = math.floor(X), math.floor(Y)
	const SX, SY = smooth(X - IX), smooth(Y - IY)
	const A, B = hash(IX, IY), hash(IX + 1, IY)
	const C, D = hash(IX, IY + 1), hash(IX + 1, IY + 1)
	const Top = A + (B - A) * SX
	const Bottom = C + (D - C) * SX
	return Top + (Bottom - Top) * SY
end

-- square texture, Pixel(nx, ny) gets coordinates in -1..1 and returns r, g, b (0-255) and alpha (0-1)
local function makeTexture(Pixels: number, Pixel: (NX: number, NY: number) -> (number, number, number, number)): Content?
	const Ok, Created = pcall(function()
		return AssetService:CreateEditableImage({ Size = Vector2.new(Pixels, Pixels) })
	end)
	if not Ok or Created == nil then
		warn("[NightSky] could not create EditableImage:", Created)
		return nil
	end

	const Image = Created :: EditableImage
	const Buf = buffer.create(Pixels * Pixels * 4)
	const Half = Pixels * 0.5
	for Y = 0, Pixels - 1 do
		const NY = (Y + 0.5) / Half - 1
		for X = 0, Pixels - 1 do
			const NX = (X + 0.5) / Half - 1
			const R, G, B, A = Pixel(NX, NY)
			const Off = (Y * Pixels + X) * 4
			buffer.writeu8(Buf, Off, math.clamp(math.floor(R + 0.5), 0, 255))
			buffer.writeu8(Buf, Off + 1, math.clamp(math.floor(G + 0.5), 0, 255))
			buffer.writeu8(Buf, Off + 2, math.clamp(math.floor(B + 0.5), 0, 255))
			buffer.writeu8(Buf, Off + 3, math.clamp(math.floor(A * 255 + 0.5), 0, 255))
		end
	end
	Image:WritePixelsBuffer(Vector2.zero, Vector2.new(Pixels, Pixels), Buf)
	return Content.fromObject(Image)
end

local function makeLabel(Name: string, Texture: Content, Parent: Instance): ImageLabel
	const Label = Instance.new("ImageLabel")
	Label.Name = Name
	Label.AnchorPoint = Vector2.new(0.5, 0.5)
	Label.BackgroundTransparency = 1
	Label.BorderSizePixel = 0
	Label.ImageContent = Texture
	Label.ImageTransparency = 1
	Label.ZIndex = 0
	Label.Visible = false
	Label.Parent = Parent
	return Label
end

-- Setup --

const LocalPlayer = Players.LocalPlayer
const PlayerGui = LocalPlayer:WaitForChild("PlayerGui")
const RenderGui = PlayerGui:WaitForChild(RENDER_GUI_NAME) :: ScreenGui

-- moon surface: soft dark maria from noise, a few craters with a lit rim, darker toward the edge
const Rng = Random.new(1337)
const Craters: { { X: number, Y: number, Radius: number } } = {}
for _ = 1, CRATER_COUNT do
	const Angle = Rng:NextNumber(0, math.tau)
	const Dist = math.sqrt(Rng:NextNumber()) * 0.8
	table.insert(Craters, {
		X = math.cos(Angle) * Dist,
		Y = math.sin(Angle) * Dist,
		Radius = Rng:NextNumber(0.04, 0.09),
	})
end

const DiscTexture = makeTexture(DISC_PIXELS, function(NX: number, NY: number): (number, number, number, number)
	const R = math.sqrt(NX * NX + NY * NY)
	if R >= 1 then
		return 255, 255, 255, 0
	end

	const Maria = valueNoise(NX * 2.6 + 5, NY * 2.6 + 9) * 0.65 + valueNoise(NX * 6 + 1, NY * 6 + 3) * 0.35
	local Shade = 0.97 - smooth((0.55 - Maria) / 0.2) * 0.22 - R * R * 0.12

	for _, Crater in Craters do
		const DX, DY = NX - Crater.X, NY - Crater.Y
		const D = math.sqrt(DX * DX + DY * DY)
		if D < Crater.Radius then
			Shade -= 0.07 * (1 - D / Crater.Radius)
		elseif D < Crater.Radius * 1.25 then
			Shade += 0.05 * (1 - (D - Crater.Radius) / (Crater.Radius * 0.25))
		end
	end

	-- one pixel of anti-aliasing on the rim
	const Edge = smooth((1 - R) * DISC_PIXELS * 0.5)
	return 240 * Shade, 238 * Shade, 226 * Shade, Edge
end)

const GlowTexture = makeTexture(GLOW_PIXELS, function(NX: number, NY: number): (number, number, number, number)
	const R = math.sqrt(NX * NX + NY * NY)
	const A = (0.85 * math.exp(-R * R * 14) + 0.4 * math.exp(-R * R * 3.5)) * smooth((1 - R) / 0.2)
	return 255, 255, 255, A
end)

if DiscTexture == nil or GlowTexture == nil then
	-- no EditableImages, still run the cycle so the world and sky change
	Night.StartCycle()
	return
end

-- glow first so the disc draws on top of it (same ZIndex, creation order decides)
const MoonGlow = makeLabel("MoonGlow", GlowTexture, RenderGui)
MoonGlow.ImageColor3 = Color3.fromRGB(170, 195, 255)
const MoonDisc = makeLabel("MoonDisc", DiscTexture, RenderGui)

type Star = {
	Dir: vector,
	Base: number,
	Speed: number,
	Phase: number,
	Label: Frame,
	Shown: boolean,
}

const Stars: { Star } = {}
while #Stars < STAR_COUNT do
	-- uniform point on the sphere
	const Y = Rng:NextNumber(-1, 1)
	if Y < STAR_MIN_Y then
		continue
	end
	const Theta = Rng:NextNumber(0, math.tau)
	const Flat = math.sqrt(1 - Y * Y)

	-- plenty of dim ones, a few bright ones
	const Base = 0.3 + Rng:NextNumber() ^ 2 * 0.7
	const Size = if Base > 0.9 then 3 elseif Base > 0.6 then 2 else 1
	const Pick = Rng:NextNumber()
	const Color = if Pick < 0.2
		then Color3.fromRGB(255, 225, 190)
		elseif Pick < 0.45 then Color3.fromRGB(190, 210, 255)
		else Color3.fromRGB(255, 255, 255)

	const Label = Instance.new("Frame")
	Label.Name = "Star"
	Label.AnchorPoint = Vector2.new(0.5, 0.5)
	Label.Size = UDim2.fromOffset(Size, Size)
	Label.BackgroundColor3 = Color
	Label.BackgroundTransparency = 1
	Label.BorderSizePixel = 0
	Label.ZIndex = 0
	Label.Visible = false
	Label.Parent = RenderGui

	table.insert(Stars, {
		Dir = vector.create(Flat * math.cos(Theta), Y, Flat * math.sin(Theta)),
		Base = Base,
		Speed = Rng:NextNumber(1.5, 4),
		Phase = Rng:NextNumber(0, math.tau),
		Label = Label,
		Shown = false,
	})
end

local AllHidden = true
local MoonVisibility = 0 -- 0 to 1, how much of the moon the camera can see (eased)

local function hideEverything()
	if AllHidden then
		return
	end
	AllHidden = true
	MoonDisc.Visible = false
	MoonGlow.Visible = false
	for _, Star in Stars do
		Star.Label.Visible = false
		Star.Shown = false
	end
end

Night.StartCycle()

-- Update Loop --

const Connection = RunService.RenderStepped:Connect(function(dt: number)
	const Camera = workspace.CurrentCamera
	if Camera == nil or MoonDisc.Parent == nil then
		return
	end

	const Factor = Night.GetFactor()
	if Factor <= 0.01 then
		hideEverything()
		return
	end
	AllHidden = false

	const CamCF = Camera.CFrame
	const Right, Up, Look = CamCF.RightVector, CamCF.UpVector, CamCF.LookVector
	const Size = RenderGui.AbsoluteSize
	const FocalFrac = 0.5 / math.tan(math.rad(Camera.FieldOfView) * 0.5)
	const ScreenCX, ScreenCY = Size.X * 0.5, Size.Y * 0.5
	const Scale = FocalFrac * Size.Y

	-- moon --
	const MoonDir = Lighting:GetMoonDirection()
	const MoonElevation = math.deg(math.asin(math.clamp(MoonDir.Y, -1, 1)))
	const MoonFade = smooth((MoonElevation - MOON_SET_FADE_END) / (MOON_SET_FADE_START - MOON_SET_FADE_END))
	const MoonX, MoonY, MoonZ = MoonDir:Dot(Right), MoonDir:Dot(Up), MoonDir:Dot(Look)

	if MoonZ > 0.02 and MoonFade > 0 then
		-- can the camera actually see the moon? ease toward the answer so it fades instead of popping
		const Clear = SkyOcclusion.GetClearFraction(MoonDir, MOON_ANGULAR_RADIUS)
		MoonVisibility += (Clear - MoonVisibility) * (1 - math.exp(-MOON_FADE_SPEED * dt))

		const Strength = smooth(Factor) * MoonFade * MoonVisibility
		const Diameter = math.max(3, 2 * math.tan(MOON_ANGULAR_RADIUS) * Scale)
		const MoonPos = UDim2.fromOffset(ScreenCX + (MoonX / MoonZ) * Scale, ScreenCY - (MoonY / MoonZ) * Scale)

		-- a bit warm when low, cool white when high
		const Tint = Color3.fromRGB(255, 214, 160):Lerp(Color3.fromRGB(225, 232, 255), math.clamp(MoonElevation / 25, 0, 1))

		MoonDisc.Visible = true
		MoonDisc.Position = MoonPos
		MoonDisc.Size = UDim2.fromOffset(Diameter, Diameter)
		MoonDisc.ImageColor3 = Tint
		MoonDisc.ImageTransparency = 1 - Strength

		MoonGlow.Visible = true
		MoonGlow.Position = MoonPos
		MoonGlow.Size = UDim2.fromOffset(Diameter * MOON_GLOW_SCALE, Diameter * MOON_GLOW_SCALE)
		MoonGlow.ImageTransparency = 1 - MOON_GLOW_STRENGTH * Strength
	else
		MoonDisc.Visible = false
		MoonGlow.Visible = false
	end

	-- stars --
	const StarFactor = smooth((Factor - STARS_FADE_IN_FROM) / STARS_FADE_IN_RANGE)
	if StarFactor <= 0 then
		for _, Star in Stars do
			if Star.Shown then
				Star.Label.Visible = false
				Star.Shown = false
			end
		end
		return
	end

	-- the field turns slowly with the time of day
	const Spin = Lighting.ClockTime / 24 * math.tau * STAR_SPIN
	const SpinCos, SpinSin = math.cos(Spin), math.sin(Spin)
	const Clock = os.clock()
	const RightV = vector.create(Right.X, Right.Y, Right.Z)
	const UpV = vector.create(Up.X, Up.Y, Up.Z)
	const LookV = vector.create(Look.X, Look.Y, Look.Z)

	for _, Star in Stars do
		const D = Star.Dir
		const Dir = vector.create(D.x * SpinCos - D.z * SpinSin, D.y, D.x * SpinSin + D.z * SpinCos)
		const Z = vector.dot(Dir, LookV)
		const Label = Star.Label
		if Z <= 0.02 then
			if Star.Shown then
				Label.Visible = false
				Star.Shown = false
			end
			continue
		end

		const Twinkle = 0.75 + 0.25 * math.sin(Clock * Star.Speed + Star.Phase)
		const Alpha = StarFactor * Star.Base * Twinkle
		Label.Position = UDim2.fromOffset(
			ScreenCX + (vector.dot(Dir, RightV) / Z) * Scale,
			ScreenCY - (vector.dot(Dir, UpV) / Z) * Scale
		)
		Label.BackgroundTransparency = 1 - Alpha
		if not Star.Shown then
			Label.Visible = true
			Star.Shown = true
		end
	end
end)

RenderGui.Destroying:Connect(function()
	Connection:Disconnect()
end)