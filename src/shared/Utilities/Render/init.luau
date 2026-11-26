--!strict
--!native
--!optimize 2

--[=[
	@class Renderer
	OOP software rendering service managing isolated pre-allocated staging/partition buffers,
	2-pass parallel worker Actor pipelines, adaptive viewport scaling, self-created GUI
	viewports, and direct per-band EditableImage upload.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const RenderRoot = SharedFolder:WaitForChild("Utilities"):WaitForChild("Render")
const ControllerFolder = RenderRoot:WaitForChild("Controller")
const ControllerTheoryFolder = SharedFolder:WaitForChild("Utilities"):WaitForChild("ControllerTheory")

-- Libraries --
const SystemsConfigs = require(SharedFolder:WaitForChild("SystemsConfigs"))
const ECSMain = require(SharedFolder:WaitForChild("ECSMain"))
const RenderingRep =
	require(ControllerTheoryFolder:WaitForChild("ControllerReps"):WaitForChild("RenderingRep"))
const VerticeFile = require(RenderRoot:WaitForChild("Core"):WaitForChild("VerticeFile"))
const BufferHelper = require(RenderRoot:WaitForChild("Core"):WaitForChild("BufferHelper"))
const TextureTable = require(RenderRoot:WaitForChild("Texture"):WaitForChild("TextureTable"))
const CameraService = require(RenderRoot:WaitForChild("Camera"):WaitForChild("CameraService"))
const RenderEntityStageHelper = require(ControllerFolder:WaitForChild("RenderEntityStageHelper"))
const RenderWorkerGateway = require(ControllerFolder:WaitForChild("RenderWorkerGateway"))
const WorkerPartitionHelper = require(ControllerFolder:WaitForChild("WorkerPartitionHelper"))

-- Storage --
const RenderECSStorage = require(RenderRoot:WaitForChild("ECSStorage"))

-- Configs --
const DEFAULT_WIDTH = SystemsConfigs.RenderWidth :: number
const DEFAULT_HEIGHT = SystemsConfigs.RenderHeight :: number
const DEFAULT_CAMERA_VIEW = SystemsConfigs.DefaultCameraView :: string
const ACTOR_COUNT = SystemsConfigs.ActorCount :: number
const UNTEXTURED_STRIDE = SystemsConfigs.UntexturedBufferLayoutSize :: number
const TEXTURED_STRIDE = SystemsConfigs.RenderBufferLayoutSize :: number
const DEFAULT_GUI_NAME = SystemsConfigs.RendererScreenGuiName :: string
const FRAME_IN_FLIGHT_TIMEOUT = SystemsConfigs.FrameInFlightTimeout :: number
const UPSCALE_HYSTERESIS_PIXELS = SystemsConfigs.UpscaleHysteresisPixels :: number
const TEXTURE_SYNC_BROADCAST_FRAMES = SystemsConfigs.TextureSyncBroadcastFrames :: number
const STAGED_TRIANGLE_CAPACITY = SystemsConfigs.StagedTriangleCapacity :: number
const CLIP_SCRATCH_BYTES = SystemsConfigs.ClipScratchBufferBytes :: number
const PARALLEL_STAGE_THRESHOLD = SystemsConfigs.ParallelStageEntityThreshold :: number

export type RenderOptions = {
	Width: number?,
	Height: number?,
	GuiName: string?,
	Storage: ECSMain.ECSStorage?,
	Camera: CameraService.CameraObject?,
}

export type RenderObject = {
	ClassName: string,
	BaseWidth: number,
	BaseHeight: number,
	Width: number,
	Height: number,
	ImageSize: Vector2,
	GuiName: string,
	Storage: ECSMain.ECSStorage,
	Camera: CameraService.CameraObject,
	CameraFrame: RenderEntityStageHelper.CameraFrame,
	CachedCameraCFrame: CFrame?,
	CachedCameraPosVec: vector,
	CachedCameraFOV: number,
	CachedProjWidth: number,
	CachedProjHeight: number,
	CachedFocalLength: number,
	ScreenGui: ScreenGui?,
	ImageLabel: ImageLabel?,
	EditableImage: EditableImage?,
	Initialized: boolean,
	Received: number,
	ExpectedWorkers: number,
	StagedReceived: number,
	ExpectedStageChunks: number,
	CurrentFrame: number,
	ActiveFrameWidth: number,
	ActiveFrameHeight: number,
	PrevDirtyMinY: number,
	PrevDirtyMaxY: number,
	FrameInFlight: boolean,
	LastDispatchClock: number,
	LastGatherCpuTime: number,
	MaxStageCpuTime: number,
	MaxWorkerCpuTime: number,
	UploadCpuTime: number,
	PendingImageSyncFrames: number,
	PendingTextureSyncFrames: number,
	LastTextureVersion: number,
	LoadedTextureBuffers: { [number]: buffer }?,
	LastStagedTriangleCount: number,
	StagedTriangleCapacity: number,
	WorkerActors: { Actor },
	BandStarts: { number },
	BandEnds: { number },
	WorkerBandWeights: { number },
	WorkerRasterCpuTimes: { number },
	ChunkUntexTris: { buffer },
	ChunkUntexBounds: { buffer },
	ChunkUntexCounts: { number },
	ChunkTexTris: { buffer },
	ChunkTexBounds: { buffer },
	ChunkTexCounts: { number },
	WorkerUntexSlices: { buffer },
	WorkerUntexBytes: { number },
	WorkerTexSlices: { buffer },
	WorkerTexBytes: { number },
	ScatterReq: WorkerPartitionHelper.ScatterRequest,
	StageScratch: RenderEntityStageHelper.StageScratch,
	StageOutput: RenderEntityStageHelper.StageOutput,
	RowWorkDiff: buffer,
	CumulativeWork: buffer,
	RowToWorker: buffer,
	Init: (self: RenderObject, TargetParent: Instance?, BindWorkers: boolean?) -> (),
	DrawFrame: (self: RenderObject) -> boolean,
	Destroy: (self: RenderObject) -> (),
}

-- Buffers --
const PreDispatchTriangleBuffer = buffer.create(4) :: buffer

-- Tables --
local Renderer = {}
Renderer.__index = Renderer

-- Local Functions --

local function resizeRenderer(self: RenderObject, NewWidth: number, NewHeight: number)
	const CeilingWidth = math.min(self.BaseWidth, DEFAULT_WIDTH) :: number
	const CeilingHeight = math.min(self.BaseHeight, DEFAULT_HEIGHT) :: number
	const ClampedWidth = math.clamp(math.floor(NewWidth), 1, CeilingWidth) :: number
	const ClampedHeight = math.clamp(math.floor(NewHeight), 1, CeilingHeight) :: number
	if ClampedWidth == self.Width and ClampedHeight == self.Height then
		return
	end

	self.Width = ClampedWidth
	self.Height = ClampedHeight
	self.ImageSize = Vector2.new(ClampedWidth, ClampedHeight)
	self.CachedProjWidth = -1
	self.CachedProjHeight = -1
	self.PrevDirtyMinY = 0
	self.PrevDirtyMaxY = ClampedHeight - 1
	buffer.fill(self.RowWorkDiff, 0, 0, (ClampedHeight + 1) * 4)
end

local function syncAdaptiveResolution(self: RenderObject)
	if self.FrameInFlight then
		return
	end
	const CeilingWidth = math.min(self.BaseWidth, DEFAULT_WIDTH) :: number
	const CeilingHeight = math.min(self.BaseHeight, DEFAULT_HEIGHT) :: number
	const TargetWidth: number, TargetHeight: number = RenderingRep.Interpret(CeilingWidth, CeilingHeight)
	if TargetWidth == self.Width and TargetHeight == self.Height then
		return
	end
	if TargetWidth > self.Width and TargetWidth < CeilingWidth and (TargetWidth - self.Width) < UPSCALE_HYSTERESIS_PIXELS then
		return
	end
	resizeRenderer(self, TargetWidth, TargetHeight)
end

local function applyControllerDownscale(self: RenderObject, TargetScore: number, OverLimitSeconds: number)
	if self.FrameInFlight or OverLimitSeconds <= 0 then
		return
	end
	const CeilingWidth = math.min(self.BaseWidth, DEFAULT_WIDTH) :: number
	const CeilingHeight = math.min(self.BaseHeight, DEFAULT_HEIGHT) :: number
	const TargetWidth: number, TargetHeight: number =
		RenderingRep.Interpret(CeilingWidth, CeilingHeight, TargetScore)
	if TargetWidth >= self.Width and TargetHeight >= self.Height then
		return
	end
	resizeRenderer(self, TargetWidth, TargetHeight)
	const ActiveLabel = self.ImageLabel
	if ActiveLabel and ActiveLabel.ImageRectSize ~= self.ImageSize then
		ActiveLabel.ImageRectOffset = Vector2.zero
		ActiveLabel.ImageRectSize = self.ImageSize
	end
end

local function handleStageChunkReturned(
	self: RenderObject,
	ChunkIdx: number, FrameId: number,
	UntexTris: buffer, UntexBounds: buffer, UntexCount: number,
	TexTris: buffer, TexBounds: buffer, TexCount: number,
	ChunkRowDiff: buffer, StageElapsed: number
)
	if FrameId ~= self.CurrentFrame then
		return
	end
	if StageElapsed > self.MaxStageCpuTime then
		self.MaxStageCpuTime = StageElapsed
	end

	self.ChunkUntexTris[ChunkIdx] = UntexTris
	self.ChunkUntexBounds[ChunkIdx] = UntexBounds
	self.ChunkUntexCounts[ChunkIdx] = UntexCount
	self.ChunkTexTris[ChunkIdx] = TexTris
	self.ChunkTexBounds[ChunkIdx] = TexBounds
	self.ChunkTexCounts[ChunkIdx] = TexCount
	self.LastStagedTriangleCount += UntexCount + TexCount

	const MergeStart = os.clock() :: number
	const ActiveHeight = self.ActiveFrameHeight
	const MasterDiff = self.RowWorkDiff
	for RowY = 0, ActiveHeight do
		const Off = RowY * 4 :: number
		buffer.writei32(MasterDiff, Off, buffer.readi32(MasterDiff, Off) + buffer.readi32(ChunkRowDiff, Off))
	end
	self.LastGatherCpuTime += os.clock() - MergeStart

	self.StagedReceived += 1
	if self.StagedReceived < self.ExpectedStageChunks then
		return
	end

	const DispatchStart = os.clock() :: number
	const WorkerActors = self.WorkerActors
	const WorkerCount = #WorkerActors
	const BandStarts: { number }, BandEnds: { number } = self.BandStarts, self.BandEnds

	const CurMinY: number, CurMaxY: number = WorkerPartitionHelper.PartitionWorkerBands(
		MasterDiff, self.CumulativeWork, self.RowToWorker, ActiveHeight, WorkerCount, BandStarts, BandEnds,
		self.WorkerBandWeights, self.PrevDirtyMinY, self.PrevDirtyMaxY, true
	)
	self.PrevDirtyMinY = CurMinY
	self.PrevDirtyMaxY = CurMaxY
	const ScatterReq = self.ScatterReq
	ScatterReq.ChunkCount = self.ExpectedStageChunks
	ScatterReq.ActiveHeight = ActiveHeight
	ScatterReq.WorkerCount = WorkerCount
	WorkerPartitionHelper.ScatterDualChunksToWorkers(ScatterReq)

	RenderWorkerGateway.DispatchTileBands(
		WorkerActors,
		self.WorkerUntexSlices, self.WorkerUntexBytes,
		self.WorkerTexSlices, self.WorkerTexBytes,
		BandStarts, BandEnds, FrameId, self.ActiveFrameWidth, ActiveHeight
	)
	self.LastGatherCpuTime += os.clock() - DispatchStart
end

local function handleBandReturned(
	self: RenderObject,
	_FrameId: number,
	WorkerCpuTime: number,
	UploadCpuTime: number,
	BandStartY: number?,
	BandEndY: number?,
	WorkerIdx: number?
)
	if WorkerCpuTime > self.MaxWorkerCpuTime then
		self.MaxWorkerCpuTime = WorkerCpuTime
	end
	if WorkerIdx ~= nil and WorkerIdx >= 1 and WorkerIdx <= self.ExpectedWorkers then
		self.WorkerRasterCpuTimes[WorkerIdx] = WorkerCpuTime
	elseif BandStartY ~= nil then
		const Starts: { number }, Ends: { number }, RasterTimes: { number } =
			self.BandStarts, self.BandEnds, self.WorkerRasterCpuTimes
		for Idx = 1, self.ExpectedWorkers do
			if Starts[Idx] == BandStartY and Ends[Idx] == BandEndY then
				RasterTimes[Idx] = WorkerCpuTime
				break
			end
		end
	end
	self.UploadCpuTime += UploadCpuTime
	self.Received += 1
	if self.Received < self.ExpectedWorkers then
		return
	end

	WorkerPartitionHelper.UpdateAdaptiveBandWeights(
		self.WorkerBandWeights, self.WorkerRasterCpuTimes, self.ExpectedWorkers
	)

	const ActiveLabel = self.ImageLabel
	const ActiveImageSize = self.ImageSize
	if ActiveLabel and ActiveLabel.ImageRectSize ~= ActiveImageSize then
		ActiveLabel.ImageRectOffset = Vector2.zero
		ActiveLabel.ImageRectSize = ActiveImageSize
	end

	const TotalRenderCpu = self.LastGatherCpuTime + self.MaxStageCpuTime + self.MaxWorkerCpuTime + self.UploadCpuTime
	self.Received = 0
	self.FrameInFlight = false
	RenderingRep.ReportFeedback(TotalRenderCpu)
end

-- Functions --
-- ============================================================================
-- 1. OOP RENDERER CONSTRUCTOR & PUBLIC METHODS
-- ============================================================================

--[=[
	Constructs a new OOP Renderer instance with isolated pre-allocated dual-stream and tile-band buffers.
	@param Options RenderOptions? -- Optional resolution, GUI name, storage, and camera overrides.
	@return RenderObject -- Newly constructed renderer instance.
]=]
function Renderer.New(Options: RenderOptions?): RenderObject
	const Opts: RenderOptions = Options or {}
	const Width = math.clamp(math.floor((Opts.Width or DEFAULT_WIDTH) :: number), 1, DEFAULT_WIDTH) :: number
	const Height = math.clamp(math.floor((Opts.Height or DEFAULT_HEIGHT) :: number), 1, DEFAULT_HEIGHT) :: number
	const StagedCapacity = STAGED_TRIANGLE_CAPACITY :: number

	const StagedUntexTris = buffer.create(StagedCapacity * UNTEXTURED_STRIDE)
	const StagedUntexBounds = buffer.create(StagedCapacity * 4)
	const StagedTexTris = buffer.create(StagedCapacity * TEXTURED_STRIDE)
	const StagedTexBounds = buffer.create(StagedCapacity * 4)
	const RowWorkDiff = buffer.create((DEFAULT_HEIGHT + 1) * 4)
	const RowToWorker = buffer.create(DEFAULT_HEIGHT)

	const ScreenVertices = buffer.create(VerticeFile.MaxShapeVertices * 12)
	const ProjectedShapeVerts = buffer.create(VerticeFile.MaxShapeVertices * 12)
	const ProjectedVertices = buffer.create(CLIP_SCRATCH_BYTES)
	const ClipBufferA = buffer.create(CLIP_SCRATCH_BYTES)
	const ClipBufferB = buffer.create(CLIP_SCRATCH_BYTES)

	const ChunkUntexTris = {} :: { buffer }
	const ChunkUntexBounds = {} :: { buffer }
	const ChunkUntexCounts = table.create(ACTOR_COUNT, 0) :: { number }
	const ChunkTexTris = {} :: { buffer }
	const ChunkTexBounds = {} :: { buffer }
	const ChunkTexCounts = table.create(ACTOR_COUNT, 0) :: { number }
	const WorkerUntexSlices = {} :: { buffer }
	const WorkerUntexBytes = table.create(ACTOR_COUNT, 0) :: { number }
	const WorkerTexSlices = {} :: { buffer }
	const WorkerTexBytes = table.create(ACTOR_COUNT, 0) :: { number }

	const RawRenderer = {
		ClassName = "Renderer",
		BaseWidth = Width,
		BaseHeight = Height,
		Width = Width,
		Height = Height,
		ImageSize = Vector2.new(Width, Height),
		GuiName = Opts.GuiName or DEFAULT_GUI_NAME,
		Storage = Opts.Storage or RenderECSStorage,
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
		CachedCameraCFrame = nil :: CFrame?,
		CachedCameraPosVec = vector.zero,
		CachedCameraFOV = -1,
		CachedProjWidth = -1,
		CachedProjHeight = -1,
		CachedFocalLength = 0,
		ScreenGui = nil :: ScreenGui?,
		ImageLabel = nil :: ImageLabel?,
		EditableImage = nil :: EditableImage?,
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
		FrameInFlight = false,
		LastDispatchClock = 0,
		LastGatherCpuTime = 0,
		MaxStageCpuTime = 0,
		MaxWorkerCpuTime = 0,
		UploadCpuTime = 0,
		PendingImageSyncFrames = 0,
		PendingTextureSyncFrames = 0,
		LastTextureVersion = -1,
		LoadedTextureBuffers = nil :: { [number]: buffer }?,
		LastStagedTriangleCount = 0,
		StagedTriangleCapacity = StagedCapacity,
		WorkerActors = {} :: { Actor },
		BandStarts = table.create(ACTOR_COUNT, 0) :: { number },
		BandEnds = table.create(ACTOR_COUNT, 0) :: { number },
		WorkerBandWeights = table.create(ACTOR_COUNT, 1 / ACTOR_COUNT) :: { number },
		WorkerRasterCpuTimes = table.create(ACTOR_COUNT, 0) :: { number },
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
			ScreenVertices = ScreenVertices,
			ProjectedShapeVerts = ProjectedShapeVerts,
			ProjectedVertices = ProjectedVertices,
			ClipBufferA = ClipBufferA,
			ClipBufferB = ClipBufferB,
		},
		StageOutput = {
			UntexTris = StagedUntexTris,
			UntexBounds = StagedUntexBounds,
			UntexCount = 0,
			MaxUntex = StagedCapacity,
			TexTris = StagedTexTris,
			TexBounds = StagedTexBounds,
			TexCount = 0,
			MaxTex = StagedCapacity,
			RowWorkDiff = RowWorkDiff,
		},
		RowWorkDiff = RowWorkDiff,
		CumulativeWork = buffer.create(DEFAULT_HEIGHT * 4),
		RowToWorker = RowToWorker,
	}

	const UntypedRenderer: any = setmetatable(RawRenderer, Renderer)
	return UntypedRenderer :: RenderObject
end

--[=[
	Initializes the display GUI, EditableImage viewport, Actor worker bindings, and initial texture sync state.
	@param self RenderObject -- Renderer instance.
	@param TargetParent Instance? -- Optional GUI parent (defaults to LocalPlayer.PlayerGui).
	@param BindWorkers boolean? -- Whether to bind parallel worker Actor listeners (defaults to true).
]=]
function Renderer.Init(self: RenderObject, TargetParent: Instance?, BindWorkers: boolean?)
	if self.Initialized then
		return
	end

	const ShouldBindWorkers = (BindWorkers ~= false) :: boolean
	const ScreenGui: ScreenGui, ImageLabel: ImageLabel, EditableImg: EditableImage =
		RenderWorkerGateway.CreateDisplayGui(TargetParent, self.Width, self.Height, self.GuiName)
	self.ScreenGui = ScreenGui
	self.ImageLabel = ImageLabel
	self.EditableImage = EditableImg

	self.WorkerActors = RenderWorkerGateway.InitializeWorkers(
		ShouldBindWorkers,
		function(
			ChunkIdx: number, FrameId: number,
			UntexTris: buffer, UntexBounds: buffer, UntexCount: number,
			TexTris: buffer, TexBounds: buffer, TexCount: number,
			ChunkRowDiff: buffer, StageElapsed: number
		)
			handleStageChunkReturned(
				self, ChunkIdx, FrameId,
				UntexTris, UntexBounds, UntexCount,
				TexTris, TexBounds, TexCount,
				ChunkRowDiff, StageElapsed
			)
		end,
		function(FrameId: number, WorkerCpuTime: number, UploadCpuTime: number, BandStartY: number?, BandEndY: number?, WorkerIdx: number?)
			handleBandReturned(self, FrameId, WorkerCpuTime, UploadCpuTime, BandStartY, BandEndY, WorkerIdx)
		end,
		function(): (number, EditableImage?)
			return self.CurrentFrame, self.EditableImage
		end
	)

	if ShouldBindWorkers then
		const BoundCamera = self.Camera
		BoundCamera:SetCameraHost(nil)
		BoundCamera:SetCameraView(DEFAULT_CAMERA_VIEW)
	end

	self.LastTextureVersion = TextureTable.GetVersion()
	self.LoadedTextureBuffers = TextureTable.GetAllCachedBuffers()
	self.PendingImageSyncFrames = TEXTURE_SYNC_BROADCAST_FRAMES
	self.PendingTextureSyncFrames = TEXTURE_SYNC_BROADCAST_FRAMES
	self.Initialized = true
	RenderingRep.BindResolutionHandler(self, function(TargetScore: number, OverLimitSeconds: number)
		applyControllerDownscale(self, TargetScore, OverLimitSeconds)
	end)
end

--[=[
	Advances one frame of adaptive resolution, camera caching, texture sync, and 2-pass parallel worker rendering.
	@param self RenderObject -- Renderer instance.
	@return boolean -- True if the frame was dispatched or completed synchronously; false if skipped while in-flight.
]=]
function Renderer.DrawFrame(self: RenderObject): boolean
	if not self.Initialized then
		self:Init(nil, true)
	end

	const NowClock = os.clock() :: number
	if self.FrameInFlight then
		if (NowClock - self.LastDispatchClock) < FRAME_IN_FLIGHT_TIMEOUT then
			return false
		end
		self.FrameInFlight = false
		self.PrevDirtyMinY = 0
		self.PrevDirtyMaxY = self.Height - 1
	end

	syncAdaptiveResolution(self)

	const Storage = self.Storage
	const BoundCamera = self.Camera
	const Width: number, Height: number = self.Width, self.Height
	RenderEntityStageHelper.SyncCameraCache(self, BoundCamera.CameraCFrame, BoundCamera.CameraFOV, Width, Height)

	const WorkerActors = self.WorkerActors
	const ExpectedWorkers = #WorkerActors :: number
	const FrameId = self.CurrentFrame + 1 :: number
	self.CurrentFrame = FrameId
	self.ActiveFrameWidth = Width
	self.ActiveFrameHeight = Height
	self.Received = 0
	self.StagedReceived = 0
	self.ExpectedWorkers = ExpectedWorkers
	self.LastDispatchClock = NowClock
	self.LastGatherCpuTime = 0
	self.MaxStageCpuTime = 0
	self.MaxWorkerCpuTime = 0
	self.UploadCpuTime = 0
	const PrevStagedTriangles = self.LastStagedTriangleCount :: number
	self.LastStagedTriangleCount = 0

	const CurrentTextureVersion = TextureTable.GetVersion() :: number
	if CurrentTextureVersion ~= self.LastTextureVersion then
		self.LastTextureVersion = CurrentTextureVersion
		self.LoadedTextureBuffers = TextureTable.GetAllCachedBuffers()
		self.PendingTextureSyncFrames = TEXTURE_SYNC_BROADCAST_FRAMES
	end
	if self.PendingImageSyncFrames > 0 and self.EditableImage then
		self.PendingImageSyncFrames -= 1
		RenderWorkerGateway.BroadcastTargetImage(WorkerActors, self.EditableImage)
	end
	if self.PendingTextureSyncFrames > 0 and self.LoadedTextureBuffers then
		self.PendingTextureSyncFrames -= 1
		RenderWorkerGateway.BroadcastTextures(WorkerActors, self.LoadedTextureBuffers)
	end

	if ExpectedWorkers == 0 then
		buffer.fill(self.RowWorkDiff, 0, 0, (Height + 1) * 4)
		const UCount: number, TCount: number = RenderEntityStageHelper.StageEntitiesDual(
			Storage, self.CameraFrame, self.StageScratch, self.StageOutput
		)
		self.LastStagedTriangleCount = UCount + TCount
		const ActiveLabel = self.ImageLabel
		if ActiveLabel and ActiveLabel.ImageRectSize ~= self.ImageSize then
			ActiveLabel.ImageRectOffset = Vector2.zero
			ActiveLabel.ImageRectSize = self.ImageSize
		end
		RenderingRep.ReportFeedback(os.clock() - NowClock)
		return true
	end

	const EntityCount = Storage.ECSData.GetCounts().EntityECSCount :: number
	if EntityCount <= 0 then
		const ActiveImg = self.EditableImage
		if ActiveImg and self.PrevDirtyMinY <= self.PrevDirtyMaxY then
			const ClearMinY = math.max(0, self.PrevDirtyMinY) :: number
			const ClearMaxY = math.min(Height - 1, self.PrevDirtyMaxY) :: number
			const ClearRows = ClearMaxY - ClearMinY + 1 :: number
			if ClearRows > 0 then
				const ClearBytes = Width * ClearRows * 4 :: number
				const Template = BufferHelper.EnsureClearTemplate(ClearBytes)
				local ClearSlice = Template :: buffer
				if buffer.len(Template) ~= ClearBytes then
					ClearSlice = buffer.create(ClearBytes)
					buffer.copy(ClearSlice, 0, Template, 0, ClearBytes)
				end
				ActiveImg:WritePixelsBuffer(Vector2.new(0, ClearMinY), Vector2.new(Width, ClearRows), ClearSlice)
			end
		end
		self.PrevDirtyMinY = Height
		self.PrevDirtyMaxY = -1
		const ActiveLabel = self.ImageLabel
		if ActiveLabel and ActiveLabel.ImageRectSize ~= self.ImageSize then
			ActiveLabel.ImageRectOffset = Vector2.zero
			ActiveLabel.ImageRectSize = self.ImageSize
		end
		RenderingRep.ReportFeedback(os.clock() - NowClock)
		return true
	end

	buffer.fill(self.RowWorkDiff, 0, 0, (Height + 1) * 4)
	if EntityCount <= PARALLEL_STAGE_THRESHOLD then
		const StageStart = os.clock() :: number
		const UntexCount: number, TexCount: number = RenderEntityStageHelper.StageEntitiesDual(
			Storage, self.CameraFrame, self.StageScratch, self.StageOutput
		)
		self.MaxStageCpuTime = os.clock() - StageStart
		self.LastStagedTriangleCount = UntexCount + TexCount
		self.ExpectedStageChunks = 1
		self.ChunkUntexTris[1] = self.StageOutput.UntexTris
		self.ChunkUntexBounds[1] = self.StageOutput.UntexBounds
		self.ChunkUntexCounts[1] = UntexCount
		self.ChunkTexTris[1] = self.StageOutput.TexTris
		self.ChunkTexBounds[1] = self.StageOutput.TexBounds
		self.ChunkTexCounts[1] = TexCount

		const DispatchStart = os.clock() :: number
		const BandStarts: { number }, BandEnds: { number } = self.BandStarts, self.BandEnds
		const CurMinY: number, CurMaxY: number = WorkerPartitionHelper.PartitionWorkerBands(
			self.RowWorkDiff, self.CumulativeWork, self.RowToWorker, Height, ExpectedWorkers, BandStarts, BandEnds,
			self.WorkerBandWeights, self.PrevDirtyMinY, self.PrevDirtyMaxY, true
		)
		self.PrevDirtyMinY = CurMinY
		self.PrevDirtyMaxY = CurMaxY
		const ScatterReq = self.ScatterReq
		ScatterReq.ChunkCount = 1
		ScatterReq.ActiveHeight = Height
		ScatterReq.WorkerCount = ExpectedWorkers
		WorkerPartitionHelper.ScatterDualChunksToWorkers(ScatterReq)
		buffer.writeu32(PreDispatchTriangleBuffer, 0, self.LastStagedTriangleCount)
		RenderingRep.ReportFeedback(os.clock() - NowClock, PreDispatchTriangleBuffer)
		RenderWorkerGateway.DispatchTileBands(
			WorkerActors,
			self.WorkerUntexSlices, self.WorkerUntexBytes,
			self.WorkerTexSlices, self.WorkerTexBytes,
			BandStarts, BandEnds, FrameId, Width, Height
		)
		self.FrameInFlight = true
		self.LastGatherCpuTime = os.clock() - DispatchStart
		return true
	end

	const PredictedTriangles = if PrevStagedTriangles > 0 then PrevStagedTriangles else EntityCount * 12 :: number
	buffer.writeu32(PreDispatchTriangleBuffer, 0, PredictedTriangles)
	RenderingRep.ReportFeedback(os.clock() - NowClock, PreDispatchTriangleBuffer)
	if self.Width ~= Width or self.Height ~= Height then
		self.ActiveFrameWidth = self.Width
		self.ActiveFrameHeight = self.Height
		RenderEntityStageHelper.SyncCameraCache(self, BoundCamera.CameraCFrame, BoundCamera.CameraFOV, self.Width, self.Height)
	end

	const DispatchedChunks = RenderWorkerGateway.DispatchStageChunks(
		WorkerActors, Storage, EntityCount, self.CameraFrame, FrameId
	) :: number
	self.ExpectedStageChunks = DispatchedChunks
	self.FrameInFlight = DispatchedChunks > 0
	self.LastGatherCpuTime = os.clock() - NowClock
	return true
end

--[=[
	Destroys managed GUI and EditableImage resources and resets initialization state.
	@param self RenderObject -- Renderer instance.
]=]
function Renderer.Destroy(self: RenderObject)
	RenderingRep.BindResolutionHandler(self, nil)
	self.Initialized = false
	self.FrameInFlight = false
	if #self.WorkerActors > 0 then
		RenderWorkerGateway.BroadcastTargetImage(self.WorkerActors, nil)
	end
	if self.ScreenGui then
		self.ScreenGui:Destroy()
		self.ScreenGui = nil
		self.ImageLabel = nil
	end
	if self.EditableImage then
		self.EditableImage:Destroy()
		self.EditableImage = nil
	end
end

return Renderer
