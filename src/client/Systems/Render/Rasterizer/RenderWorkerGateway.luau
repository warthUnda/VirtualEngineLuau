--!strict
--!optimize 2

--[=[
	@class RenderWorkerGateway
	Manages display `ScreenGui`/`EditableImage` creation, parallel worker `Actor`
	lifecycle, pre-parallel item organization dispatch (`OrganizeItems` +
	`SendOrganizedBands`), and direct tile-band dispatch.
]=]

-- Services --
const Players = game:GetService("Players") :: Players
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage
const AssetService = game:GetService("AssetService") :: AssetService

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const ConfigsFolder = SharedFolder:WaitForChild("Configs")
const RenderRoot = script.Parent.Parent
const WorkerTemplate = RenderRoot:WaitForChild("Worker"):WaitForChild("ParallelWorker") :: LocalScript

-- Libraries --
const RenderConfig = require(ConfigsFolder:WaitForChild("RenderConfig"))
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const QuadRendererHelper = require(RenderRoot:WaitForChild("QuadRenderer"):WaitForChild("QuadRendererHelper"))
const WorkerItemOrganizer = require(script.Parent:WaitForChild("WorkerItemOrganizer"))

-- Configs --
const ACTOR_COUNT = RenderConfig.ActorCount :: number
const TEXTURE_SIZE = RenderConfig.TextureSize :: number
const IMAGE_LABEL_NAME = RenderConfig.RendererImageLabelName :: string
const SCANLINE_OVERLAY_NAME = "ScanlineOverlay" :: string
const SCANLINE_BAND_COUNT = math.max(1, RenderConfig.ScanlineBandCount) :: number
const MAX_WORKER_SLOTS = RenderConfig.MaxWorkerSlots :: number
const PLAYER_GUI_TIMEOUT = 10 :: number
const WORKER_FOLDER_NAME = "RenderWorkers" :: string

-- Buffers
const EmptyPayload = buffer.create(0) :: buffer
const ScanlineMaskPixels = buffer.create(8) :: buffer
buffer.writeu32(ScanlineMaskPixels, 0, 0xFF000000)
buffer.writeu32(ScanlineMaskPixels, 4, 0)

-- Tables --
const OrganizedItemCounts = table.create(MAX_WORKER_SLOTS, 0) :: { number }
const OrganizedSliceCaps = table.create(MAX_WORKER_SLOTS, 0) :: { number }
const OrganizedPosSlices, OrganizedSizeSlices, OrganizedDirSlices = {} :: { buffer }, {} :: { buffer }, {} :: { buffer }
const OrganizedVisSlices, OrganizedPropSlices = {} :: { buffer }, {} :: { buffer }

local RenderWorkerGateway = {}

-- Functions --
-- ============================================================================
-- 1. DISPLAY GUI & WORKER LIFECYCLE
-- ============================================================================

--[=[
	Creates the display `ScreenGui`, `ViewportLabel`, half-height `EditableImage`,
	and GPU-tiled `1x2` black `ScanlineOverlay` locked to `RenderConfig.ScanlineBandCount` bands.
	@param TargetParent Instance? -- Optional GUI parent override (defaults to `PlayerGui`).
	@param Width number -- Framebuffer width in pixels.
	@param Height number -- Logical framebuffer height in pixels.
	@param GuiName string -- ScreenGui instance name.
	@return (ScreenGui?, ImageLabel?, EditableImage?, ImageLabel?, EditableImage?) -- Created display objects.
]=]
function RenderWorkerGateway.CreateDisplayGui(
	TargetParent: Instance?, Width: number, Height: number, GuiName: string
): (ScreenGui?, ImageLabel?, EditableImage?, ImageLabel?, EditableImage?)
	const LocalPlayer = Players.LocalPlayer :: Player
	const ResolvedParent: Instance? = TargetParent
		or (if LocalPlayer then LocalPlayer:WaitForChild("PlayerGui", PLAYER_GUI_TIMEOUT) else nil)
	if not ResolvedParent then
		warn("[Renderer] PlayerGui did not load within timeout; display GUI not created.")
		return nil, nil, nil, nil, nil
	end

	const PackedHeight = math.max(1, Height // 2) :: number
	const Success: boolean, CreatedResult: any = pcall(function()
		return AssetService:CreateEditableImage({ Size = Vector2.new(Width, PackedHeight) })
	end)
	if not Success or not CreatedResult then
		warn("[Renderer] Failed to create EditableImage:", CreatedResult)
		return nil, nil, nil, nil, nil
	end
	const EditableImg = CreatedResult :: EditableImage

	const CreatedGui = Instance.new("ScreenGui")
	CreatedGui.Name, CreatedGui.IgnoreGuiInset, CreatedGui.ResetOnSpawn, CreatedGui.Enabled = GuiName, true, false, true
	CreatedGui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling

	const CreatedLabel = Instance.new("ImageLabel")
	CreatedLabel.Name = IMAGE_LABEL_NAME
	CreatedLabel.AnchorPoint, CreatedLabel.Position, CreatedLabel.Size =
		Vector2.zero, UDim2.fromScale(0, 0), UDim2.fromScale(1, 1)
	CreatedLabel.BackgroundTransparency, CreatedLabel.BorderSizePixel, CreatedLabel.ZIndex = 1, 0, 1
	CreatedLabel.ResampleMode = Enum.ResamplerMode.Pixelated
	CreatedLabel.ImageRectOffset, CreatedLabel.ImageRectSize = Vector2.zero, Vector2.new(Width, PackedHeight)
	CreatedLabel.ImageContent = Content.fromObject(EditableImg) :: Content
	CreatedLabel.Parent = CreatedGui

	local ScanlineOverlay: ImageLabel? = nil
	local ScanlineImg: EditableImage? = nil
	const MaskOk: boolean, MaskResult: any = pcall(function()
		return AssetService:CreateEditableImage({ Size = Vector2.new(1, 2) })
	end)
	if MaskOk and MaskResult then
		const CreatedMaskImg = MaskResult :: EditableImage
		CreatedMaskImg:WritePixelsBuffer(Vector2.zero, Vector2.new(1, 2), ScanlineMaskPixels)
		const CreatedOverlay = Instance.new("ImageLabel")
		CreatedOverlay.Name = SCANLINE_OVERLAY_NAME
		CreatedOverlay.AnchorPoint, CreatedOverlay.Position, CreatedOverlay.Size =
			Vector2.zero, UDim2.fromScale(0, 0), UDim2.fromScale(1, 1)
		CreatedOverlay.BackgroundTransparency, CreatedOverlay.BorderSizePixel, CreatedOverlay.ZIndex = 1, 0, 2
		CreatedOverlay.ScaleType, CreatedOverlay.ResampleMode = Enum.ScaleType.Tile, Enum.ResamplerMode.Pixelated
		CreatedOverlay.TileSize = UDim2.new(1, 0, 1 / SCANLINE_BAND_COUNT, 0)
		CreatedOverlay.ImageContent = Content.fromObject(CreatedMaskImg) :: Content
		CreatedOverlay.Parent = CreatedGui
		ScanlineOverlay, ScanlineImg = CreatedOverlay, CreatedMaskImg
	end

	CreatedGui.Parent = ResolvedParent
	return CreatedGui, CreatedLabel, EditableImg, ScanlineOverlay, ScanlineImg
end

--[=[
	Spawns parallel `Actor` workers and wires the `BandReturnEvent` completion listener.
	@param BindWorkers boolean -- Whether to spawn parallel worker Actors.
	@param OnBandReturned function -- Callback invoked when a worker finishes rasterizing its Y-band.
	@param GetActiveFrameAndImage function -- Accessor returning `(ActiveFrameId, EditableImage?)`.
	@return ({ Actor }, Folder?, { RBXScriptConnection }) -- Worker actors, folder, and event connections.
]=]
function RenderWorkerGateway.InitializeWorkers(
	BindWorkers: boolean,
	OnBandReturned: (number, number, number, number, number?, number?, buffer?, number?, number?, number?, buffer?) -> (),
	GetActiveFrameAndImage: () -> (number, EditableImage?)
): ({ Actor }, Folder?, { RBXScriptConnection })
	if not BindWorkers then
		return {}, nil, {}
	end
	const LocalPlayer = Players.LocalPlayer :: Player
	if not LocalPlayer then
		return {}, nil, {}
	end

	const PlayerScripts = LocalPlayer:WaitForChild("PlayerScripts")
	const ExistingFolder = PlayerScripts:FindFirstChild(WORKER_FOLDER_NAME)
	if ExistingFolder then
		ExistingFolder:Destroy()
	end

	const WorkerFolder = Instance.new("Folder")
	WorkerFolder.Name = WORKER_FOLDER_NAME
	const BandReturnEvent = Instance.new("BindableEvent")
	BandReturnEvent.Name, BandReturnEvent.Parent = "BandReturnEvent", WorkerFolder

	const Connections = {
		BandReturnEvent.Event:Connect(function(
			BandPixelSlice: buffer, FrameId: number, BandStartY: number, BandEndY: number, _BandWidth: number,
			WorkerComputeSeconds: number, WorkerUploadSeconds: number, WorkerIdx: number,
			BandInfoSlice: buffer?, StageElapsed: number?, TriCount: number?, GatherElapsed: number?
		)
			const ActiveFrameId: number = GetActiveFrameAndImage()
			if FrameId ~= ActiveFrameId then
				return
			end
			OnBandReturned(
				FrameId, WorkerComputeSeconds, WorkerUploadSeconds, WorkerIdx,
				BandStartY, BandEndY, BandInfoSlice, StageElapsed, TriCount, GatherElapsed, BandPixelSlice
			)
		end),
	}

	const PrepActor = Instance.new("Actor")
	PrepActor.Name, PrepActor.Parent = "RenderPrepWorker", WorkerFolder
	PrepActor:SetAttribute("IsPrepWorker", true)
	const PrepScript = WorkerTemplate:Clone()
	PrepScript.Name, PrepScript.Enabled, PrepScript.Parent = "ParallelWorker", true, PrepActor

	const WorkerActors = {} :: { Actor }
	for i = 1, ACTOR_COUNT do
		const WorkerActor = Instance.new("Actor")
		WorkerActor.Name, WorkerActor.Parent = "RenderWorker" .. tostring(i), WorkerFolder
		WorkerActor:SetAttribute("WorkerIndex", i)
		const WorkerScript = WorkerTemplate:Clone()
		WorkerScript.Name, WorkerScript.Enabled, WorkerScript.Parent = "ParallelWorker", true, WorkerActor
		table.insert(WorkerActors, WorkerActor)
	end
	WorkerFolder.Parent = PlayerScripts
	return WorkerActors, WorkerFolder, Connections
end

--[=[
	Disconnects worker events and destroys `WorkerFolder`.
	@param WorkerFolder Folder? -- Worker container folder.
	@param Connections { RBXScriptConnection } -- Active event connections.
]=]
function RenderWorkerGateway.ShutdownWorkers(WorkerFolder: Folder?, Connections: { RBXScriptConnection })
	for _, Connection: RBXScriptConnection in ipairs(Connections) do
		Connection:Disconnect()
	end
	table.clear(Connections)
	if WorkerFolder then
		WorkerFolder:Destroy()
	end
end

--[=[
	Returns whether every `Actor` in `WorkerActors` (and `RenderPrepWorker` when present) has `WorkerReady == true`.
	@param WorkerActors { Actor } -- Spawned worker actors.
	@return boolean -- True when all workers are ready.
]=]
function RenderWorkerGateway.AreWorkersReady(WorkerActors: { Actor }): boolean
	const Count = #WorkerActors :: number
	if Count <= 0 then
		return false
	end
	for i = 1, Count do
		if WorkerActors[i]:GetAttribute("WorkerReady") ~= true then
			return false
		end
	end
	const Folder = WorkerActors[1].Parent
	const PrepActor = if Folder then Folder:FindFirstChild("RenderPrepWorker") else nil
	if PrepActor ~= nil and PrepActor:GetAttribute("WorkerReady") ~= true then
		return false
	end
	return true
end

--[=[
	Broadcasts `TargetImage` to all `WorkerActors`.
	@param WorkerActors { Actor } -- Spawned worker actors.
	@param TargetImage EditableImage? -- Active framebuffer target.
]=]
function RenderWorkerGateway.BroadcastTargetImage(WorkerActors: { Actor }, TargetImage: EditableImage?)
	for _, TargetActor: Actor in ipairs(WorkerActors) do
		TargetActor:SendMessage("Set Target Image", TargetImage)
	end
end

--[=[
	Broadcasts `LoadedTextureBuffers` to all `WorkerActors`.
	@param WorkerActors { Actor } -- Spawned worker actors.
	@param LoadedTextureBuffers { [number]: buffer } -- Map of `TextureId -> RGBA buffer`.
]=]
function RenderWorkerGateway.BroadcastTextures(WorkerActors: { Actor }, LoadedTextureBuffers: { [number]: buffer })
	for _, TargetActor: Actor in ipairs(WorkerActors) do
		TargetActor:SendMessage("Set Texture Table", LoadedTextureBuffers, TEXTURE_SIZE, TEXTURE_SIZE)
	end
end

-- ============================================================================
-- 2. PRE-PARALLEL ITEM ORGANIZATION & DIRECT WORKER DISPATCH
-- ============================================================================

--[=[
	Organizes visible entities into per-worker Y-band slices before parallel execution starts.
	@param WorkerCount number -- Active parallel worker Actor count.
	@param Storage EcsTypes.EcsStorageTable -- Source ECS storage table.
	@param EntityCount number -- Visible entity count.
	@param SortedIds buffer? -- Optional front-to-back `u32` entity key buffer.
	@param SubScratch any? -- Optional virtual subdivision scratch table.
	@param Cam any -- Active `CameraFrame`.
	@param RowToWorker buffer -- `u8` scanline-to-worker lookup table.
	@param ActiveHeight number -- Active frame height in scanlines.
	@return number -- Number of worker slots organized.
]=]
function RenderWorkerGateway.OrganizeItems(
	WorkerCount: number, Storage: EcsTypes.EcsStorageTable, EntityCount: number,
	SortedIds: buffer?, SubScratch: any?, Cam: any, RowToWorker: buffer, ActiveHeight: number
): number
	return WorkerItemOrganizer.OrganizeItems(
		WorkerCount, Storage, EntityCount, SortedIds, SubScratch, Cam, RowToWorker, ActiveHeight,
		OrganizedItemCounts, OrganizedSliceCaps,
		OrganizedPosSlices, OrganizedSizeSlices, OrganizedDirSlices, OrganizedVisSlices, OrganizedPropSlices
	)
end

--[=[
	Dispatches pre-organized per-band entity slices, shadows, and sprites so each worker stages
	and immediately jumps to rasterization without any serial sync or peer data transfer.
	@param WorkerActors { Actor } -- Spawned worker actors.
	@param CamOrBuf any -- Packed `CameraFrame` buffer or `CameraFrame` table.
	@param ShadowSlices { buffer }? -- Optional per-worker pre-scattered shadow triangle slices.
	@param ShadowBytes { number }? -- Optional per-worker shadow byte lengths.
	@param BandStarts { number } -- Per-worker inclusive start scanlines.
	@param BandEnds { number } -- Per-worker inclusive end scanlines.
	@param ActiveWidth number -- Active logical frame width.
	@param ActiveHeight number -- Active logical frame height.
	@param SpriteSlice buffer -- Staged billboard sprite slice.
	@param SpriteCount number -- Staged billboard sprite count.
	@param FrameId number -- Monotonic frame identifier.
	@param GatherElapsed number -- Pre-parallel cull + organize elapsed seconds.
]=]
function RenderWorkerGateway.SendOrganizedBands(
	WorkerActors: { Actor }, CamOrBuf: any, ShadowSlices: { buffer }?, ShadowBytes: { number }?,
	BandStarts: { number }, BandEnds: { number }, ActiveWidth: number, ActiveHeight: number,
	SpriteSlice: buffer, SpriteCount: number, FrameId: number, GatherElapsed: number,
	SubtreeMasks: { number }?
)
	const HasSprites = (SpriteCount > 0) :: boolean
	for i, TargetActor: Actor in ipairs(WorkerActors) do
		const StartY: number, EndY: number = BandStarts[i], BandEnds[i]
		const SendSprites = (
			HasSprites and QuadRendererHelper.HasBandOverlap(SpriteSlice, SpriteCount, StartY, EndY)
		) :: boolean
		TargetActor:SendMessage(
			"Stage And Rasterize",
			OrganizedPosSlices[i] or EmptyPayload, OrganizedSizeSlices[i] or EmptyPayload,
			OrganizedDirSlices[i] or EmptyPayload, OrganizedVisSlices[i] or EmptyPayload,
			OrganizedPropSlices[i] or EmptyPayload, OrganizedItemCounts[i] or 0,
			CamOrBuf, FrameId, StartY, EndY, ActiveWidth, ActiveHeight, i,
			if ShadowSlices ~= nil then ShadowSlices[i] else EmptyPayload,
			if ShadowBytes ~= nil then ShadowBytes[i] else 0,
			if SendSprites then SpriteSlice else EmptyPayload, if SendSprites then SpriteCount else 0,
			if i == 1 then GatherElapsed else 0,
			if SubtreeMasks ~= nil then SubtreeMasks[i] else nil
		)
	end
end

--[=[
	Dispatches pre-staged per-worker triangle slices and Y-band sprite slices for tile rasterization.
	@param WorkerActors { Actor } -- Spawned worker actors.
	@param UntexSlices { buffer } -- Per-worker untextured triangle slices.
	@param UntexBytes { number } -- Per-worker untextured byte counts.
	@param TexSlices { buffer } -- Per-worker textured triangle slices.
	@param TexBytes { number } -- Per-worker textured byte counts.
	@param BandStarts { number } -- Per-worker inclusive start scanlines.
	@param BandEnds { number } -- Per-worker inclusive end scanlines.
	@param FrameId number -- Monotonic frame identifier.
	@param ActiveWidth number -- Active logical frame width.
	@param ActiveHeight number -- Active logical frame height.
	@param SpriteSlice buffer? -- Optional staged billboard sprite slice.
	@param SpriteCount number? -- Optional staged billboard sprite count.
]=]
function RenderWorkerGateway.DispatchTileBands(
	WorkerActors: { Actor }, UntexSlices: { buffer }, UntexBytes: { number }, TexSlices: { buffer }, TexBytes: { number },
	BandStarts: { number }, BandEnds: { number }, FrameId: number, ActiveWidth: number, ActiveHeight: number,
	SpriteSlice: buffer?, SpriteCount: number?
)
	const Count = (SpriteCount or 0) :: number
	const HasSprites = (Count > 0 and SpriteSlice ~= nil) :: boolean
	for i, TargetActor: Actor in ipairs(WorkerActors) do
		const StartY: number, EndY: number = BandStarts[i], BandEnds[i]
		const SendSprites = (
			HasSprites and QuadRendererHelper.HasBandOverlap(SpriteSlice :: buffer, Count, StartY, EndY)
		) :: boolean
		TargetActor:SendMessage(
			"Execute Rendering", UntexSlices[i], UntexBytes[i], TexSlices[i], TexBytes[i],
			FrameId, StartY, EndY, ActiveWidth, ActiveHeight, i,
			if SendSprites then SpriteSlice else EmptyPayload, if SendSprites then Count else 0
		)
	end
end

return RenderWorkerGateway
