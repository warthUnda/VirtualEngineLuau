--!strict
--!native
--!optimize 2

-- Services --
const AssetService = game:GetService("AssetService") :: AssetService
const Lighting = game:GetService("Lighting") :: Lighting
const Players = game:GetService("Players") :: Players
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage
const RunService = game:GetService("RunService") :: RunService

-- Imports --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const RenderConfig = require(SharedFolder:WaitForChild("Configs"):WaitForChild("RenderConfig"))
const Night = require(SharedFolder:WaitForChild("SubSystems"):WaitForChild("Night"))
const SkyOcclusion = require(script.Parent:WaitForChild("SkyOcclusion"))

-- Settings --
const RENDER_GUI_NAME = RenderConfig.RendererScreenGuiName :: string
const STAR_COUNT = 140 :: number
const STAR_MIN_Y = -0.05 :: number
const STAR_SPIN = 0.25 :: number
const STARS_FADE_IN_FROM = 0.35 :: number
const STARS_FADE_IN_RANGE = 0.5 :: number
const ALPHA_QUANT_STEPS = 32 :: number
const INV_ALPHA_QUANT = (1 / ALPHA_QUANT_STEPS) :: number

const MOON_ANGULAR_RADIUS = math.rad(4) :: number
const TAN_MOON_RADIUS = math.tan(MOON_ANGULAR_RADIUS) :: number
const MOON_GLOW_SCALE = 12 :: number
const MOON_GLOW_STRENGTH = 0.35 :: number
const MOON_SET_FADE_START = 6 :: number
const MOON_SET_FADE_END = -3 :: number
const MOON_FADE_SPEED = 12 :: number
const DISC_PIXELS = 128 :: number
const GLOW_PIXELS = 128 :: number
const CRATER_COUNT = 14 :: number

type Star = {
	Dir: vector, Base: number, Speed: number, Phase: number,
	Label: Frame, Shown: boolean, LastX: number, LastY: number, LastAlphaStep: number,
}

-- Functions --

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
	return (A + (B - A) * SX) + ((C + (D - C) * SX) - (A + (B - A) * SX)) * SY
end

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
			const R, G, B, A = Pixel((X + 0.5) / Half - 1, NY)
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
	Label.BackgroundTransparency, Label.BorderSizePixel = 1, 0
	Label.ImageContent, Label.ImageTransparency = Texture, 1
	Label.ZIndex, Label.Visible, Label.Parent = 0, false, Parent
	return Label
end

-- Initialization --
const LocalPlayer = Players.LocalPlayer :: Player
const RenderGui = LocalPlayer:WaitForChild("PlayerGui"):WaitForChild(RENDER_GUI_NAME) :: ScreenGui

const Rng = Random.new(1337)
const Craters: { { X: number, Y: number, Radius: number } } = {}
for _ = 1, CRATER_COUNT do
	const Angle, Dist = Rng:NextNumber(0, math.tau), math.sqrt(Rng:NextNumber()) * 0.8
	table.insert(Craters, { X = math.cos(Angle) * Dist, Y = math.sin(Angle) * Dist, Radius = Rng:NextNumber(0.04, 0.09) })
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
	return 240 * Shade, 238 * Shade, 226 * Shade, smooth((1 - R) * DISC_PIXELS * 0.5)
end)

const GlowTexture = makeTexture(GLOW_PIXELS, function(NX: number, NY: number): (number, number, number, number)
	const R = math.sqrt(NX * NX + NY * NY)
	return 255, 255, 255, (0.85 * math.exp(-R * R * 14) + 0.4 * math.exp(-R * R * 3.5)) * smooth((1 - R) / 0.2)
end)

if DiscTexture == nil or GlowTexture == nil then
	Night.StartCycle()
	return
end

const MoonGlow = makeLabel("MoonGlow", GlowTexture, RenderGui)
MoonGlow.ImageColor3 = Color3.fromRGB(170, 195, 255)
const MoonDisc = makeLabel("MoonDisc", DiscTexture, RenderGui)
const WarmMoonTint = Color3.fromRGB(255, 214, 160)
const CoolMoonTint = Color3.fromRGB(225, 232, 255)

const Stars: { Star } = {}
while #Stars < STAR_COUNT do
	const Y = Rng:NextNumber(-1, 1)
	if Y < STAR_MIN_Y then
		continue
	end
	const Theta, Flat = Rng:NextNumber(0, math.tau), math.sqrt(1 - Y * Y)
	const Base = 0.3 + Rng:NextNumber() ^ 2 * 0.7
	const Size = if Base > 0.9 then 3 elseif Base > 0.6 then 2 else 1
	const Pick = Rng:NextNumber()
	const Color = if Pick < 0.2
		then Color3.fromRGB(255, 225, 190)
		elseif Pick < 0.45 then Color3.fromRGB(190, 210, 255)
		else Color3.fromRGB(255, 255, 255)

	const Label = Instance.new("Frame")
	Label.Name = "Star"
	Label.AnchorPoint, Label.Size = Vector2.new(0.5, 0.5), UDim2.fromOffset(Size, Size)
	Label.BackgroundColor3, Label.BackgroundTransparency, Label.BorderSizePixel = Color, 1, 0
	Label.ZIndex, Label.Visible, Label.Parent = 0, false, RenderGui

	table.insert(Stars, {
		Dir = vector.create(Flat * math.cos(Theta), Y, Flat * math.sin(Theta)),
		Base = Base, Speed = Rng:NextNumber(1.5, 4), Phase = Rng:NextNumber(0, math.tau),
		Label = Label, Shown = false, LastX = -99999, LastY = -99999, LastAlphaStep = -1,
	})
end

local AllHidden, MoonVisibility = true, 0

local function hideEverything()
	if AllHidden then
		return
	end
	AllHidden = true
	MoonDisc.Visible, MoonGlow.Visible = false, false
	for _, Star in Stars do
		if Star.Shown then
			Star.Label.Visible, Star.Shown = false, false
		end
	end
end

Night.StartCycle()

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
	const ScreenCX, ScreenCY, Scale = Size.X * 0.5, Size.Y * 0.5, FocalFrac * Size.Y

	const MoonDir = Lighting:GetMoonDirection()
	const MoonElevation = math.deg(math.asin(math.clamp(MoonDir.Y, -1, 1)))
	const MoonFade = smooth((MoonElevation - MOON_SET_FADE_END) / (MOON_SET_FADE_START - MOON_SET_FADE_END))
	const MoonX, MoonY, MoonZ = MoonDir:Dot(Right), MoonDir:Dot(Up), MoonDir:Dot(Look)

	if MoonZ > 0.02 and MoonFade > 0 then
		const Clear = SkyOcclusion.GetClearFraction(MoonDir, MOON_ANGULAR_RADIUS)
		MoonVisibility += (Clear - MoonVisibility) * (1 - math.exp(-MOON_FADE_SPEED * dt))
		const Strength = smooth(Factor) * MoonFade * MoonVisibility
		const Diameter = math.max(3, 2 * TAN_MOON_RADIUS * Scale)
		const InvMoonZ = 1 / MoonZ :: number
		const MoonPos = UDim2.fromOffset(ScreenCX + MoonX * InvMoonZ * Scale, ScreenCY - MoonY * InvMoonZ * Scale)

		MoonDisc.Visible, MoonDisc.Position = true, MoonPos
		MoonDisc.Size = UDim2.fromOffset(Diameter, Diameter)
		MoonDisc.ImageColor3 = WarmMoonTint:Lerp(CoolMoonTint, math.clamp(MoonElevation / 25, 0, 1))
		MoonDisc.ImageTransparency = 1 - Strength

		MoonGlow.Visible, MoonGlow.Position = true, MoonPos
		MoonGlow.Size = UDim2.fromOffset(Diameter * MOON_GLOW_SCALE, Diameter * MOON_GLOW_SCALE)
		MoonGlow.ImageTransparency = 1 - MOON_GLOW_STRENGTH * Strength
	else
		MoonDisc.Visible, MoonGlow.Visible = false, false
	end

	const StarFactor = smooth((Factor - STARS_FADE_IN_FROM) / STARS_FADE_IN_RANGE)
	if StarFactor <= 0 then
		for _, Star in Stars do
			if Star.Shown then
				Star.Label.Visible, Star.Shown = false, false
			end
		end
		return
	end

	const Spin = Lighting.ClockTime / 24 * math.tau * STAR_SPIN
	const SpinCos, SpinSin = math.cos(Spin), math.sin(Spin)
	const Clock = os.clock()
	const RightV = vector.create(Right.X, Right.Y, Right.Z)
	const UpV = vector.create(Up.X, Up.Y, Up.Z)
	const LookV = vector.create(Look.X, Look.Y, Look.Z)

	for i = 1, STAR_COUNT do
		const Star = Stars[i]
		const D = Star.Dir
		const Dir = vector.create(D.x * SpinCos - D.z * SpinSin, D.y, D.x * SpinSin + D.z * SpinCos)
		const Z = vector.dot(Dir, LookV)
		const Label = Star.Label
		if Z <= 0.02 then
			if Star.Shown then
				Label.Visible, Star.Shown = false, false
			end
			continue
		end

		const InvZ = 1 / Z :: number
		const PxX = math.floor(ScreenCX + vector.dot(Dir, RightV) * InvZ * Scale + 0.5) :: number
		const PxY = math.floor(ScreenCY - vector.dot(Dir, UpV) * InvZ * Scale + 0.5) :: number
		if PxX ~= Star.LastX or PxY ~= Star.LastY then
			Star.LastX, Star.LastY = PxX, PxY
			Label.Position = UDim2.fromOffset(PxX, PxY)
		end

		const Twinkle = 0.75 + 0.25 * math.sin(Clock * Star.Speed + Star.Phase)
		const AlphaStep = math.clamp(math.floor(StarFactor * Star.Base * Twinkle * ALPHA_QUANT_STEPS + 0.5), 0, ALPHA_QUANT_STEPS) :: number
		if AlphaStep ~= Star.LastAlphaStep then
			Star.LastAlphaStep = AlphaStep
			Label.BackgroundTransparency = 1 - AlphaStep * INV_ALPHA_QUANT
		end
		if not Star.Shown then
			Label.Visible, Star.Shown = true, true
		end
	end
end)

RenderGui.Destroying:Connect(function()
	Connection:Disconnect()
end)
