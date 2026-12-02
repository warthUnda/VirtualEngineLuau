--!strict
--!native
--!optimize 2

--[=[
	@class RendererStateHelper
	Preallocates zero-churn buffers, scatter descriptors, camera frames, and worker
	tracking arrays for `Renderer.New`.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const ConfigsFolder = SharedFolder:WaitForChild("Configs")
const RenderRoot = SharedFolder:WaitForChild("Systems"):WaitForChild("Render")

-- Libraries --
const RenderConfig = require(ConfigsFolder:WaitForChild("RenderConfig"))
const CameraService = require(SharedFolder:WaitForChild("SubSystems"):WaitForChild("Camera"):WaitForChild("CameraService"))
const RenderingRep = require(RenderRoot:WaitForChild("RenderingRep"))
const RasterInfoBuffer = require(RenderRoot:WaitForChild("Rasterizer"):WaitForChild("RasterInfoBuffer"))
const VerticeFile = require(RenderRoot:WaitForChild("Geometry"):WaitForChild("Vertice"):WaitForChild("VerticeFile"))
const QuadRenderer = require(RenderRoot:WaitForChild("QuadRenderer"))

-- Configs --
const DEFAULT_WIDTH = RenderConfig.RenderWidth :: number
const DEFAULT_HEIGHT = RenderConfig.RenderHeight :: number
const ACTOR_COUNT = RenderConfig.ActorCount :: number
const TEXTURE_SIZE = RenderConfig.TextureSize :: number
const UNTEXTURED_STRIDE = RenderConfig.UntexturedBufferLayoutSize :: number
const TEXTURED_STRIDE = RenderConfig.RenderBufferLayoutSize :: number
const DEFAULT_GUI_NAME = RenderConfig.RendererScreenGuiName :: string
const TOTAL_PIXELS = (RenderConfig.RenderWidth * RenderConfig.RenderHeight) :: number
const STAGED_TRIANGLE_CAPACITY = math.max(
	RenderConfig.MinRenderStagedCapacity,
	TOTAL_PIXELS * RenderConfig.WorkerBufferMultiplier // RenderConfig.RenderBufferLayoutSize
) :: number
const CLIP_SCRATCH_BYTES = (RenderConfig.MaxClipPolygonVertices * 24) :: number

-- Tables --
local RendererStateHelper = {}

-- Functions --
-- ============================================================================
-- 1. RENDERER STATE ALLOCATION
-- ============================================================================

--[=[
	Creates the mutable state table backing a `RenderObject`.
	@param Opts { [string]: any } -- Resolved renderer options table.
	@return { [string]: any } -- Preallocated mutable renderer state.
]=]
function RendererStateHelper.CreateState(Opts: any): { [string]: any }
	const HasExplicitSize = Opts.Width ~= nil or Opts.Height ~= nil
	const MatchViewportAspect = if Opts.MatchViewportAspect ~= nil then Opts.MatchViewportAspect else not HasExplicitSize
	const Width = math.clamp(math.floor((Opts.Width or DEFAULT_WIDTH) :: number), 1, DEFAULT_WIDTH) :: number
	const Height = math.clamp(math.floor((Opts.Height or DEFAULT_HEIGHT) :: number), 1, DEFAULT_HEIGHT) :: number
	const RawTargetFps = if Opts.TargetFps ~= nil
		then Opts.TargetFps :: number
		else RenderConfig.RenderTargetFPS :: number
	const TargetFps = if RawTargetFps == RawTargetFps and RawTargetFps > 0 then RawTargetFps else 0 :: number
	const MinFrameInterval = if TargetFps > 0 then 1 / TargetFps else 0 :: number
	const StagedCap = STAGED_TRIANGLE_CAPACITY :: number
	const MaxChunkSlots = ACTOR_COUNT + 1 :: number

	const StagedUntexTris = buffer.create(StagedCap * UNTEXTURED_STRIDE)
	const StagedUntexBounds = buffer.create(StagedCap * 4)
	const StagedTexTris = buffer.create(StagedCap * TEXTURED_STRIDE)
	const StagedTexBounds = buffer.create(StagedCap * 4)
	const RowWorkDiff = buffer.create((DEFAULT_HEIGHT + 1) * 4)
	const RowToWorker = buffer.create(DEFAULT_HEIGHT)

	const ChunkUntexTris: { buffer }, ChunkUntexBounds: { buffer } = {}, {}
	const ChunkUntexCounts = table.create(MaxChunkSlots, 0) :: { number }
	const ChunkTexTris: { buffer }, ChunkTexBounds: { buffer } = {}, {}
	const ChunkTexCounts = table.create(MaxChunkSlots, 0) :: { number }
	const WorkerUntexSlices: { buffer }, WorkerTexSlices: { buffer } = {}, {}
	const WorkerUntexBytes = table.create(ACTOR_COUNT, 0) :: { number }
	const WorkerTexBytes = table.create(ACTOR_COUNT, 0) :: { number }
	const EmptyBuf = buffer.create(0)

	return {
		ClassName = "Renderer",
		BaseWidth = Width,
		BaseHeight = Height,
		Width = Width,
		Height = Height,
		ImageSize = Vector2.new(Width, Height),
		MatchViewportAspect = MatchViewportAspect,
		ResolutionScale = 1,
		ResolutionScaleProvider = if Opts.ResolutionScaleProvider ~= nil
			then Opts.ResolutionScaleProvider
			else (if not HasExplicitSize then RenderingRep.GetResolutionScale else nil),
		OnControllerFeedback = if Opts.OnControllerFeedback ~= nil
			then Opts.OnControllerFeedback
			else (if not HasExplicitSize then RenderingRep.ReportFeedback else nil),
		GuiName = Opts.GuiName or DEFAULT_GUI_NAME,
		Storage = Opts.Storage,
		Camera = Opts.Camera or CameraService.GetActiveCamera(),
		CameraFrame = {
			Pos = vector.zero,
			Right = vector.create(1, 0, 0),
			Up = vector.create(0, 1, 0),
			Look = vector.create(0, 0, -1),
			CamColX = vector.create(1, 0, 0),
			CamColY = vector.create(0, 1, 0),
			CamColZ = vector.create(0, 0, -1),
			FocalLength = 0,
			GuardBandX = 0,
			GuardBandY = 0,
			Width = Width,
			Height = Height,
			HalfWidth = Width * 0.5,
			HalfHeight = Height * 0.5,
			PlaneLeft = vector.create(1, 0, 1),
			PlaneRight = vector.create(-1, 0, 1),
			PlaneBottom = vector.create(0, 1, 1),
			PlaneTop = vector.create(0, -1, 1),
		},
		ScreenGui = nil,
		ImageLabel = nil,
		EditableImage = nil,
		Initialized = false,
		Received = 0,
		ExpectedWorkers = 0,
		StagedReceived = 0,
		ExpectedStageChunks = 0,
		CurrentFrame = 0,
		ActiveFrameWidth = Width,
		ActiveFrameHeight = Height,
		PrevDirtyMinY = 0,
		PrevDirtyMaxY = Height - 1,
		ActiveSpriteSlice = EmptyBuf,
		ActiveSpriteCount = 0,
		RawVisibleCount = 0,
		ActiveSceneStorage = nil,
		PreStagedShadowDone = false,
		PreStagedShadowCount = 0,
		FrameInFlight = false,
		TargetFps = TargetFps,
		MinFrameInterval = MinFrameInterval,
		NextRenderClock = 0,
		LastDispatchClock = 0,
		LastGatherCpuTime = 0,
		MaxStageCpuTime = 0,
		MaxWorkerCpuTime = 0,
		UploadCpuTime = 0,
		PendingImageSyncFrames = 0,
		PendingTextureSyncFrames = 0,
		LastTextureVersion = -1,
		LoadedTextureBuffers = nil,
		LastStagedTriangleCount = 0,
		CullBvh = nil,
		WorkerFolder = nil,
		PrepActor = nil,
		WorkersReadyCache = false,
		LastPrepStorage = nil,
		LastPrepCount = -1,
		LastPrepRevision = -1,
		PrepStorageEpoch = 0,
		WorkerConnections = {},
		WorkerActors = {},
		BandStarts = table.create(ACTOR_COUNT, 0),
		BandEnds = table.create(ACTOR_COUNT, 0),
		WorkerBandWeights = table.create(ACTOR_COUNT, 1 / ACTOR_COUNT),
		WorkerRasterCpuTimes = table.create(ACTOR_COUNT, 0),
		WorkerStageWeights = table.create(ACTOR_COUNT, 1 / ACTOR_COUNT),
		WorkerStageCpuTimes = table.create(ACTOR_COUNT, 0),
		ChunkUntexTris = ChunkUntexTris,
		ChunkUntexBounds = ChunkUntexBounds,
		ChunkUntexCounts = ChunkUntexCounts,
		ChunkTexTris = ChunkTexTris,
		ChunkTexBounds = ChunkTexBounds,
		ChunkTexCounts = ChunkTexCounts,
		WorkerUntexSlices = WorkerUntexSlices,
		WorkerUntexBytes = WorkerUntexBytes,
		WorkerTexSlices = WorkerTexSlices,
		WorkerTexBytes = WorkerTexBytes,
		ScatterReq = {
			ChunkUntexTris = ChunkUntexTris,
			ChunkUntexBounds = ChunkUntexBounds,
			ChunkUntexCounts = ChunkUntexCounts,
			ChunkTexTris = ChunkTexTris,
			ChunkTexBounds = ChunkTexBounds,
			ChunkTexCounts = ChunkTexCounts,
			ChunkCount = 0,
			RowToWorker = RowToWorker,
			ActiveHeight = Height,
			WorkerCount = ACTOR_COUNT,
			OutUntexSlices = WorkerUntexSlices,
			OutUntexBytes = WorkerUntexBytes,
			OutTexSlices = WorkerTexSlices,
			OutTexBytes = WorkerTexBytes,
		},
		StageScratch = {
			ScreenVertices = buffer.create(VerticeFile.MaxShapeVertices * 12),
			ProjectedShapeVerts = buffer.create(VerticeFile.MaxShapeVertices * 12),
			ProjectedVertices = buffer.create(CLIP_SCRATCH_BYTES),
			ClipBufferA = buffer.create(CLIP_SCRATCH_BYTES),
			ClipBufferB = buffer.create(CLIP_SCRATCH_BYTES),
		},
		StageOutput = {
			UntexTris = StagedUntexTris,
			UntexBounds = StagedUntexBounds,
			UntexCount = 0,
			MaxUntex = StagedCap,
			TexTris = StagedTexTris,
			TexBounds = StagedTexBounds,
			TexCount = 0,
			MaxTex = StagedCap,
			RowWorkDiff = RowWorkDiff,
		},
		RowWorkDiff = RowWorkDiff,
		CumulativeWork = buffer.create(DEFAULT_HEIGHT * 4),
		RowToWorker = RowToWorker,
		RasterInfo = RasterInfoBuffer.Create(DEFAULT_HEIGHT),
		PixelBuffer = nil,
		ZBuffer = nil,
		SyncFrameBufferBytes = 0,
		SyncBandInput = {
			UntexBuf = EmptyBuf,
			UntexBytes = 0,
			TexBuf = EmptyBuf,
			TexBytes = 0,
			TextureBuffers = {},
			TextureWidth = TEXTURE_SIZE,
			TextureHeight = TEXTURE_SIZE,
			ActiveWidth = Width,
			ActiveHeight = Height,
			BandPixelBuf = EmptyBuf,
			BandZBuf = nil,
			BandStartY = 0,
			BandEndY = Height - 1,
		},
		QuadRenderer = QuadRenderer.New(),
		OnFrameComplete = nil,
	}
end

--[=[
	Evaluates the phase-locked render cadence accumulator and advances `Self.NextRenderClock`
	when a frame is due, preventing catch-up bursts after long frame hitches.
	@param Self any -- Renderer instance state containing `MinFrameInterval` and `NextRenderClock`.
	@param NowClock number -- Monotonic timestamp in seconds (`os.clock()`).
	@return boolean -- True when the renderer should draw on this tick.
]=]
function RendererStateHelper.ShouldRenderFrame(Self: any, NowClock: number): boolean
	const MinInterval = Self.MinFrameInterval :: number
	if MinInterval <= 0 then
		return true
	end
	const NextDue = Self.NextRenderClock :: number
	if NowClock < NextDue then
		return false
	end
	const AdvancedDue = NextDue + MinInterval :: number
	Self.NextRenderClock = if NextDue <= 0 or AdvancedDue <= NowClock
		then NowClock + MinInterval
		else AdvancedDue
	return true
end

return RendererStateHelper
