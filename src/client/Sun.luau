--!strict

-- Sun
-- draws the sun and checks how much of it the camera can actually see.
--  * direction comes from Lighting:GetSunDirection(), so it follows Lighting.ClockTime
--  * SkyOcclusion shoots a few rays at the sun's disc, the fraction that get through is the visibility
--  * disc, bloom and glow sit behind the ViewportLabel (like Sky), so geometry covers them exactly
--  * lens ghosts and screen glare sit on top, and all of it fades with the visibility, so when
--    something is in front of the sun none of it shows
--  * all the soft shapes are procedural EditableImages made once at Initialize

-- Services --
const AssetService = game:GetService("AssetService")
const Lighting = game:GetService("Lighting")
const Players = game:GetService("Players")
const ReplicatedStorage = game:GetService("ReplicatedStorage")

-- Libraries --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const RenderConfig = require(SharedFolder:WaitForChild("Configs"):WaitForChild("RenderConfig"))
const SkyOcclusion = require(script.Parent:WaitForChild("SkyOcclusion"))

-- Configs --
const RENDER_GUI_NAME = RenderConfig.RendererScreenGuiName :: string

const SUN_ANGULAR_RADIUS = math.rad(2.5)
const FADE_SPEED = 12 -- how fast visibility chases its target, higher = snappier

-- the sun fades out between these elevations (degrees), fully gone at the low one
const SET_FADE_START = 4
const SET_FADE_END = -4

const DISC_TEXTURE_PIXELS = 64
const GLOW_TEXTURE_PIXELS = 128
const GHOST_TEXTURE_PIXELS = 64

-- sizes are in disc diameters, strength is the opacity at full visibility
const BLOOM_SCALE, BLOOM_STRENGTH = 5, 0.9
const GLOW_SCALE, GLOW_STRENGTH = 16, 0.45

-- ghosts sit on the line from the sun through the screen centre. Along = how far along that line
-- (negative = other side of the centre), Size = fraction of screen height
const Ghosts: { { Along: number, Size: number, Strength: number, Color: Color3 } } = {
	{ Along = -0.45, Size = 0.07, Strength = 0.10, Color = Color3.fromRGB(255, 200, 150) },
	{ Along = -0.85, Size = 0.14, Strength = 0.06, Color = Color3.fromRGB(160, 205, 255) },
	{ Along = -1.30, Size = 0.04, Strength = 0.12, Color = Color3.fromRGB(255, 235, 170) },
}

const GLARE_STRENGTH = 0.35 -- max screen wash when looking straight at an unblocked sun

export type Storage = SkyOcclusion.Storage

-- Variables --
local Gui: ScreenGui? = nil
local Disc: ImageLabel? = nil
local Bloom: ImageLabel? = nil
local Glow: ImageLabel? = nil
local Glare: Frame? = nil
const GhostLabels: { ImageLabel } = {}
local Visibility = 1

local Sun = {}

-- Local Functions --

local function smooth(T: number): number
	const C = math.clamp(T, 0, 1)
	return C * C * (3 - 2 * C)
end

-- white square texture whose alpha is Alpha(r), r = 0 at the centre and 1 at the middle of each edge
local function makeTexture(Pixels: number, Alpha: (R: number) -> number): Content?
	const Ok, Created = pcall(function()
		return AssetService:CreateEditableImage({ Size = Vector2.new(Pixels, Pixels) })
	end)
	if not Ok or Created == nil then
		warn("[Sun] could not create EditableImage:", Created)
		return nil
	end

	const Image = Created :: EditableImage
	const Buf = buffer.create(Pixels * Pixels * 4)
	const Half = Pixels * 0.5
	for Y = 0, Pixels - 1 do
		const NY = (Y + 0.5) / Half - 1
		for X = 0, Pixels - 1 do
			const NX = (X + 0.5) / Half - 1
			const A = math.clamp(Alpha(math.sqrt(NX * NX + NY * NY)), 0, 1)
			const Off = (Y * Pixels + X) * 4
			buffer.writeu8(Buf, Off, 255)
			buffer.writeu8(Buf, Off + 1, 255)
			buffer.writeu8(Buf, Off + 2, 255)
			buffer.writeu8(Buf, Off + 3, math.floor(A * 255 + 0.5))
		end
	end
	Image:WritePixelsBuffer(Vector2.zero, Vector2.new(Pixels, Pixels), Buf)
	return Content.fromObject(Image)
end

local function makeImage(Name: string, Texture: Content, Color: Color3, ZIndex: number, Parent: Instance): ImageLabel
	const Label = Instance.new("ImageLabel")
	Label.Name = Name
	Label.AnchorPoint = Vector2.new(0.5, 0.5)
	Label.BackgroundTransparency = 1
	Label.BorderSizePixel = 0
	Label.ImageContent = Texture
	Label.ImageColor3 = Color
	Label.ImageTransparency = 1
	Label.ZIndex = ZIndex
	Label.Visible = false
	Label.Parent = Parent
	return Label
end

local function setVisible(Value: boolean)
	if Disc then
		Disc.Visible = Value
	end
	if Bloom then
		Bloom.Visible = Value
	end
	if Glow then
		Glow.Visible = Value
	end
	if Glare then
		Glare.Visible = Value
	end
	for _, Ghost in GhostLabels do
		Ghost.Visible = Value
	end
end

-- Functions --

--[=[
	Builds the sun UI inside the renderer's ScreenGui. Call after Renderer:Init().
]=]
function Sun.Initialize()
	if Disc ~= nil then
		return
	end

	const PlayerGui = Players.LocalPlayer:WaitForChild("PlayerGui") :: PlayerGui
	const RenderGui = PlayerGui:WaitForChild(RENDER_GUI_NAME, 5) :: ScreenGui?
	if RenderGui == nil then
		warn("[Sun] renderer gui not found, sun not created")
		return
	end

	-- crisp edge for the disc, a bright tight core + wide soft tail for the glow, soft blob for ghosts
	const DiscTexture = makeTexture(DISC_TEXTURE_PIXELS, function(R: number): number
		return (1 - R) * (DISC_TEXTURE_PIXELS * 0.5)
	end)
	const GlowTexture = makeTexture(GLOW_TEXTURE_PIXELS, function(R: number): number
		return (0.85 * math.exp(-R * R * 14) + 0.4 * math.exp(-R * R * 3.5)) * smooth((1 - R) / 0.2)
	end)
	const GhostTexture = makeTexture(GHOST_TEXTURE_PIXELS, function(R: number): number
		return smooth((1 - R) / 0.35)
	end)
	if DiscTexture == nil or GlowTexture == nil or GhostTexture == nil then
		return
	end

	-- colours are set every frame in Step (they depend on the sun's height), white is just a start
	const White = Color3.new(1, 1, 1)
	Gui = RenderGui
	-- Sky is -1, ViewportLabel is 1. The disc, glow and bloom all sit at 0, between the two, so
	-- anything the renderer draws (walls, towers, whatever) covers them. Created in this order
	-- so the glow and bloom draw over the disc. Only the ghosts and glare go on top of the view.
	Disc = makeImage("SunDisc", DiscTexture, White, 0, RenderGui)
	Glow = makeImage("SunGlow", GlowTexture, White, 0, RenderGui)
	Bloom = makeImage("SunBloom", GlowTexture, White, 0, RenderGui)
	for I, Ghost in Ghosts do
		table.insert(GhostLabels, makeImage("SunGhost" .. I, GhostTexture, Ghost.Color, 2, RenderGui))
	end

	const GlareFrame = Instance.new("Frame")
	GlareFrame.Name = "SunGlare"
	GlareFrame.Size = UDim2.fromScale(1, 1)
	GlareFrame.BackgroundColor3 = White
	GlareFrame.BackgroundTransparency = 1
	GlareFrame.BorderSizePixel = 0
	GlareFrame.ZIndex = 3
	GlareFrame.Visible = false
	GlareFrame.Parent = RenderGui
	Glare = GlareFrame
end

--[=[
	Call once per frame AFTER Renderer:DrawFrame so the BVH is already synced to this frame.
	This also hands the renderer to SkyOcclusion, which NightSky uses for the moon, so it has
	to keep running even while the sun is down.
]=]
function Sun.Step(dt: number, RendererInstance: SkyOcclusion.RendererLike, Storage: Storage, EntityCount: number)
	SkyOcclusion.Update(RendererInstance, Storage, EntityCount)

	const Camera = workspace.CurrentCamera
	const ActiveGui, ActiveDisc, ActiveBloom, ActiveGlow, ActiveGlare = Gui, Disc, Bloom, Glow, Glare
	if
		Camera == nil
		or ActiveGui == nil
		or ActiveDisc == nil
		or ActiveBloom == nil
		or ActiveGlow == nil
		or ActiveGlare == nil
		or ActiveDisc.Parent == nil
	then
		return
	end

	-- where the sun is right now (points toward it), straight from Lighting.ClockTime
	const SunWorld = Lighting:GetSunDirection()
	const ElevationDeg = math.deg(math.asin(math.clamp(SunWorld.Y, -1, 1)))

	-- below the horizon: nothing to draw or test
	const DayFactor = smooth((ElevationDeg - SET_FADE_END) / (SET_FADE_START - SET_FADE_END))
	if DayFactor <= 0 then
		setVisible(false)
		return
	end

	const CamCF = Camera.CFrame
	const X = SunWorld:Dot(CamCF.RightVector)
	const Y = SunWorld:Dot(CamCF.UpVector)
	const Z = SunWorld:Dot(CamCF.LookVector) -- also how closely we're looking at the sun

	-- sun is behind the camera, nothing to draw or test
	if Z <= 0.02 then
		setVisible(false)
		return
	end

	-- how much of the disc can the camera see? ease toward it so it fades instead of popping
	const Target = SkyOcclusion.GetClearFraction(SunWorld, SUN_ANGULAR_RADIUS)
	Visibility += (Target - Visibility) * (1 - math.exp(-FADE_SPEED * dt))
	const Strength = Visibility * DayFactor

	-- white-ish overhead, orange near the horizon
	const Warmth = math.clamp(1 - ElevationDeg / 45, 0, 1) ^ 1.5
	const Tint = Color3.fromRGB(255, 246, 225):Lerp(Color3.fromRGB(255, 140, 60), Warmth)
	const CoreColor = Tint:Lerp(Color3.new(1, 1, 1), 0.75)

	-- same projection Sky uses: focal length in screen heights, vertical FOV
	const Size = ActiveGui.AbsoluteSize
	const FocalFrac = 0.5 / math.tan(math.rad(Camera.FieldOfView) * 0.5)
	const ScreenCX, ScreenCY = Size.X * 0.5, Size.Y * 0.5
	const SunX = ScreenCX + (X / Z) * FocalFrac * Size.Y
	const SunY = ScreenCY - (Y / Z) * FocalFrac * Size.Y
	const Diameter = math.max(2, 2 * math.tan(SUN_ANGULAR_RADIUS) * FocalFrac * Size.Y)

	setVisible(true)
	const SunPos = UDim2.fromOffset(SunX, SunY)

	-- the disc used to rely on sitting behind the viewport. now it also fades with Strength, so
	-- if the sun is blocked it goes fully transparent no matter what is drawn on top of it
	ActiveDisc.Position = SunPos
	ActiveDisc.Size = UDim2.fromOffset(Diameter, Diameter)
	ActiveDisc.ImageColor3 = CoreColor
	ActiveDisc.ImageTransparency = 1 - Strength

	ActiveBloom.Position = SunPos
	ActiveBloom.Size = UDim2.fromOffset(Diameter * BLOOM_SCALE, Diameter * BLOOM_SCALE)
	ActiveBloom.ImageColor3 = CoreColor
	ActiveBloom.ImageTransparency = 1 - BLOOM_STRENGTH * Strength

	ActiveGlow.Position = SunPos
	ActiveGlow.Size = UDim2.fromOffset(Diameter * GLOW_SCALE, Diameter * GLOW_SCALE)
	ActiveGlow.ImageColor3 = Tint
	ActiveGlow.ImageTransparency = 1 - GLOW_STRENGTH * Strength

	-- ghosts: weak when the sun is dead centre (they'd stack up) and when it's far off screen
	const OffX, OffY = SunX - ScreenCX, SunY - ScreenCY
	const FromCentre = math.sqrt(OffX * OffX + OffY * OffY) / Size.Y
	const FlareAmount = math.clamp(FromCentre / 0.2, 0, 1) * math.clamp((1.5 - FromCentre) / 0.5, 0, 1)
	for I, Label in GhostLabels do
		const Ghost = Ghosts[I]
		const GhostSize = Ghost.Size * Size.Y
		Label.Position = UDim2.fromOffset(ScreenCX + OffX * Ghost.Along, ScreenCY + OffY * Ghost.Along)
		Label.Size = UDim2.fromOffset(GhostSize, GhostSize)
		Label.ImageTransparency = 1 - Ghost.Strength * Strength * FlareAmount
	end

	-- glare: only when looking within ~30 degrees of the sun, ramps up quadratically toward it
	const Alignment = math.clamp((Z - 0.85) / 0.15, 0, 1)
	ActiveGlare.BackgroundColor3 = Tint:Lerp(Color3.new(1, 1, 1), 0.5)
	ActiveGlare.BackgroundTransparency = 1 - GLARE_STRENGTH * Alignment * Alignment * Strength
end

return Sun