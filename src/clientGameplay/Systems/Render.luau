--!strict
--!optimize 2

--[=[
	@class RenderFacade
	Gameplay-facing facade over `Shared.Systems.Render`, `QuadRenderer`, `TextureTable`,
	and `Shadows` for renderer orchestration, texture registration, and shadow budgeting.
]=]

-- Services --
const Players = game:GetService("Players") :: Players
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const SharedRenderRoot = SharedFolder:WaitForChild("Systems"):WaitForChild("Render")
const ClientFolder = (Players.LocalPlayer :: Player):WaitForChild("PlayerScripts"):WaitForChild("Client")
const ClientRenderRoot = ClientFolder:WaitForChild("Systems"):WaitForChild("Render")

-- Libraries --
const RenderConfig = require(SharedFolder:WaitForChild("Configs"):WaitForChild("RenderConfig"))
const ViewCulling = require(SharedRenderRoot:WaitForChild("Culling"):WaitForChild("ViewCulling"))
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const RendererLifecycleHelper =
	require(ClientRenderRoot:WaitForChild("Renderer"):WaitForChild("RendererLifecycleHelper"))
const QuadRendererModule = require(ClientRenderRoot:WaitForChild("QuadRenderer"))
const TextureTable = require(SharedRenderRoot:WaitForChild("Texture"):WaitForChild("TextureTable"))
const Shadows = require(ClientRenderRoot:WaitForChild("Shadows"))

export type RenderOptions = RendererLifecycleHelper.RenderOptions
export type RenderObject = RendererLifecycleHelper.RenderObject
export type QuadRenderer = QuadRendererModule.QuadRenderer

export type TextureEntry = TextureTable.TextureEntry

-- Tables --
-- the config table is the facade: assign its culling variables from a script, then call Apply()
local Render = RenderConfig

-- Functions --

-- ============================================================================
-- 1. RENDERER & QUAD SPRITE LIFECYCLE
-- ============================================================================

--[=[
	Constructs a new `RenderObject` instance with optional resolution, storage, and camera overrides.

	@param Options RenderOptions? -- Optional renderer configuration table.
	@return RenderObject -- Constructed renderer instance.
]=]
function Render.NewRenderer(Options: RenderOptions?): RenderObject
	return RendererLifecycleHelper.New(Options)
end

--[=[
	Initializes display GUI surfaces and parallel worker actors on `RendererObj`.

	@param RendererObj RenderObject -- Target renderer instance.
	@param TargetParent Instance? -- Optional GUI host override (`nil` defaults to `PlayerGui`).
	@param BindWorkers boolean? -- Optional worker toggle (`false` for headless synchronous testing).
]=]
function Render.InitRenderer(RendererObj: RenderObject, TargetParent: Instance?, BindWorkers: boolean?)
	RendererObj:Init(TargetParent, BindWorkers)
end

--[=[
	Renders a single frame from ECS storage and active OOP sprites.

	@param RendererObj RenderObject -- Target renderer instance.
	@param StorageOverride EcsTypes.EcsStorageTable? -- Optional ECS storage override.
	@param EntityCountOverride number? -- Optional high-water entity count override.
	@param CameraCFrameOverride CFrame? -- Optional camera CFrame override.
	@param CameraFOVOverride number? -- Optional vertical FOV override in degrees.
	@return boolean -- True when the frame was dispatched or rasterized.
]=]
function Render.DrawFrame(
	RendererObj: RenderObject,
	StorageOverride: EcsTypes.EcsStorageTable?,
	EntityCountOverride: number?,
	CameraCFrameOverride: CFrame?,
	CameraFOVOverride: number?
): boolean
	return RendererObj:DrawFrame(StorageOverride, EntityCountOverride, CameraCFrameOverride, CameraFOVOverride)
end

--[=[
	Tears down workers, display GUIs, and billboard sprite resources owned by `RendererObj`.

	@param RendererObj RenderObject -- Target renderer instance.
]=]
function Render.DestroyRenderer(RendererObj: RenderObject)
	RendererObj:Destroy()
end

--[=[
	Constructs a standalone `QuadRenderer` for billboard sprite compositing.

	@return QuadRenderer -- Newly constructed sprite renderer.
]=]
function Render.NewQuadRenderer(): QuadRenderer
	return QuadRendererModule.New()
end
--[=[
	Composites active OOP sprites onto `RendererObj`'s current pixel and Z buffers.

	@param SpriteRenderer QuadRenderer -- Target `QuadRenderer` instance.
	@param RendererObj RenderObject -- Target renderer owning `PixelBuffer` and `ZBuffer`.
	@param CustomOopList { any }? -- Optional custom OOP sprite list override.
	@return number -- Number of sprites drawn.
]=]
function Render.CompositeSprites(
	SpriteRenderer: QuadRenderer,
	RendererObj: RenderObject,
	CustomOopList: { any }?
): number
	return SpriteRenderer:Composite(RendererObj, CustomOopList)
end

-- ============================================================================
-- 2. TEXTURE REGISTRY & SHADOW BUDGETS
-- ============================================================================

--[=[
	Registers and optionally decodes an image asset URL inside `TextureTable`.

	@param RawUrl string -- Roblox asset URL or URI.
	@param TextureName string? -- Optional lookup alias.
	@param DecodeNow boolean? -- Whether to decode pixel data immediately (defaults to `true`).
	@return (number, boolean) -- `(TextureId, WasNewlyRegistered)`.
]=]
function Render.RegisterTextureUrl(RawUrl: string, TextureName: string?, DecodeNow: boolean?): (number, boolean)
	return TextureTable.RegisterUrl(RawUrl, TextureName, DecodeNow)
end

--[=[
	Registers an in-memory RGBA pixel buffer inside `TextureTable`.

	@param RawBuffer buffer -- Raw RGBA byte buffer.
	@param TextureName string? -- Optional lookup alias.
	@return number -- Assigned `TextureId` (`0` on failure).
]=]
function Render.RegisterTextureBuffer(RawBuffer: buffer, TextureName: string?): number
	return TextureTable.RegisterBuffer(RawBuffer, TextureName)
end

--[=[
	Resolves a registered texture name to its `TextureId` (`0` when absent).

	@param TextureName string -- Registered texture alias.
	@return number -- `TextureId` in `1..255`, or `0`.
]=]
function Render.GetTextureIdByName(TextureName: string): number
	return TextureTable.TranslateNameToId(TextureName)
end

--[=[
	Returns the cached 64x64 RGBA buffer for `TextureId`, or `nil` if unavailable.

	@param TextureId number -- Texture registry ID.
	@return buffer? -- Cached RGBA buffer.
]=]
function Render.GetTextureBuffer(TextureId: number): buffer?
	return TextureTable.GetTextureBuffer(TextureId)
end

--[=[
	Returns the URL string registered for `TextureId` (empty string if unknown).

	@param TextureId number -- Texture registry ID.
	@return string -- Registered texture URL.
]=]
function Render.GetTextureUrl(TextureId: number): string
	return TextureTable.IdToUrl[TextureId] or ""
end

--[=[
	Returns the monotonic texture cache version counter.

	@return number -- Current cache version.
]=]
function Render.GetTextureVersion(): number
	return TextureTable.GetVersion()
end

--[=[
	Updates planar shadow recompute budget and caster rebuild interval.

	@param MaxRecompute number -- Maximum shadow casters recomputed per frame `[1, 64]`.
	@param RebuildInterval number -- Frame interval between caster list rebuilds `[1, 60]`.
]=]
function Render.SetShadowBudget(MaxRecompute: number, RebuildInterval: number)
	Shadows.SetQualityBudget(MaxRecompute, RebuildInterval)
end

--[=[
	Returns the active planar shadow quality budget `(MaxRecompute, RebuildInterval)`.

	@return (number, number) -- `(MaxRecomputePerFrame, CasterRebuildInterval)`.
]=]
function Render.GetShadowBudget(): (number, number)
	return Shadows.GetQualityBudget()
end

--[=[
	Clears cached planar shadow receiver state.
]=]
function Render.ClearShadows()
	Shadows.Clear()
end

--[=[
	Re-applies the current culling, occluder, sort and subdivision variables to the running renderer.
]=]
function Render.Apply()
	ViewCulling.Reconfigure()
end
return Render
