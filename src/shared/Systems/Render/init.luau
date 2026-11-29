--!strict
--!native
--!optimize 2

--[=[
	@class Renderer
	The software renderer. Stages triangles, hands them to the worker Actors to rasterize in bands,
	and uploads the result to an EditableImage on a ScreenGui it makes itself.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const ConfigsFolder = SharedFolder:WaitForChild("Configs")
const RenderRoot = SharedFolder:WaitForChild("Systems"):WaitForChild("Render")
const ControllerFolder = RenderRoot:WaitForChild("Controller")
const CoreFolder = RenderRoot:WaitForChild("Core")

-- Libraries --
const RenderConfig = require(ConfigsFolder:WaitForChild("RenderConfig"))
const CameraConfig = require(ConfigsFolder:WaitForChild("CameraConfig"))
const EcsConfigs = require(ConfigsFolder:WaitForChild("EcsConfigs"))
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const CameraService = require(SharedFolder:WaitForChild("SubSystems"):WaitForChild("Camera"):WaitForChild("CameraService"))
const VerticeFile = require(CoreFolder:WaitForChild("VerticeFile"))
const BufferHelper = require(CoreFolder:WaitForChild("BufferHelper"))
const TileRasterizerMath = require(CoreFolder:WaitForChild("TileRasterizerMath"))
const EntityBvh = require(CoreFolder:WaitForChild("EntityBvh"))
const TextureTable = require(RenderRoot:WaitForChild("Texture"):WaitForChild("TextureTable"))
const RenderEntityStageHelper = require(ControllerFolder:WaitForChild("RenderEntityStageHelper"))
const RenderWorkerGateway = require(ControllerFolder:WaitForChild("RenderWorkerGateway"))
const WorkerPartitionHelper = require(ControllerFolder:WaitForChild("WorkerPartitionHelper"))
const Shadows = require(ControllerFolder:WaitForChild("Shadows"))
const QuadRenderer = require(script:WaitForChild("QuadRenderer"))

-- Configs --
const DEFAULT_WIDTH = RenderConfig.RenderWidth :: number
const DEFAULT_HEIGHT = RenderConfig.RenderHeight :: number
const ACTOR_COUNT = RenderConfig.ActorCount :: number
const TEXTURE_SIZE = RenderConfig.TextureSize :: number
const UNTEXTURED_STRIDE = RenderConfig.UntexturedBufferLayoutSize :: number
const TEXTURED_STRIDE = RenderConfig.RenderBufferLayoutSize :: number
const PROPERTIES_STRIDE = EcsConfigs.SettingsStride :: number
const DEFAULT_GUI_NAME = RenderConfig.RendererScreenGuiName :: string
const FRAME_IN_FLIGHT_TIMEOUT = RenderConfig.FrameInFlightTimeout :: number
const TEXTURE_SYNC_BROADCAST_FRAMES = RenderConfig.TextureSyncBroadcastFrames :: number
const STAGED_TRIANGLE_CAPACITY = RenderConfig.StagedTriangleCapacity :: number
const CLIP_SCRATCH_BYTES = RenderConfig.ClipScratchBufferBytes :: number
const PARALLEL_STAGE_THRESHOLD = RenderConfig.ParallelStageEntityThreshold :: number
const USE_BVH_CULL = ((RenderConfig :: any).UseBvhCulling ~= false) :: boolean
const DEFAULT_CAMERA_VIEW = CameraConfig.DefaultCameraView :: string

export type RenderOptions = {
	Width: number?,
	Height: number?,
	GuiName: string?,
	Storage: EcsTypes.EcsStorageTable?,
	MatchViewportAspect: boolean?,
	Camera: CameraService.CameraObject?,
}

export type RenderObject = {
	ClassName: string,
	BaseWidth: number,
	BaseHeight: number,
	Width: number,
	Height: number,
	ImageSize: Vector2,
	MatchViewportAspect: boolean,
	GuiName: string,
	Storage: EcsTypes.EcsStorageTable?,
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
	WarnedNoStorage: boolean,
	WarnedNoCamera: boolean,
	CullBvh: EntityBvh.EntityBvh?,
	WorkerFolder: Folder?,
	WorkerConnections: { RBXScriptConnection },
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
	PixelBuffer: buffer?,
	ZBuffer: buffer?,
	SyncFrameBuffer: buffer?,
	SyncFrameBufferBytes: number,
	SyncBandInput: TileRasterizerMath.BandRenderInput,
	QuadRenderer: QuadRenderer.QuadRenderer,
	OnFrameComplete: ((self: RenderObject) -> ())?,
	Init: (self: RenderObject, TargetParent: Instance?, BindWorkers: boolean?) -> (),
	DrawFrame: (
		self: RenderObject,
		StorageOverride: EcsTypes.EcsStorageTable?,
		EntityCountOverride: number?,
		CameraCFrameOverride: CFrame?,
		CameraFOVOverride: number?
	) -> boolean,
	Destroy: (self: RenderObject) -> (),
}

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
	buffer.fill(self.RowWorkDiff, 0, 0, (ClampedHeight + 1) * 4)
end

local function syncViewportAspect(self: RenderObject, ActiveCamera: Camera?)
	if not self.MatchViewportAspect or self.FrameInFlight or not ActiveCamera then
		return
	end

	const ViewportSize = ActiveCamera.ViewportSize
	if ViewportSize.X <= 1 or ViewportSize.Y <= 1 then
		return
	end

	const CeilingWidth = math.min(self.BaseWidth, DEFAULT_WIDTH) :: number
	const CeilingHeight = math.min(self.BaseHeight, DEFAULT_HEIGHT) :: number
	const ViewportAspect = ViewportSize.X / ViewportSize.Y :: number
	const CeilingAspect = CeilingWidth / CeilingHeight :: number

	local TargetWidth = CeilingWidth :: number
	local TargetHeight = CeilingHeight :: number
	if ViewportAspect >= CeilingAspect then
		TargetHeight = math.max(1, math.round(CeilingWidth / ViewportAspect))
	else
		TargetWidth = math.max(1, math.round(CeilingHeight * ViewportAspect))
	end

	resizeRenderer(self, TargetWidth, TargetHeight)
end

local function ensureFrameBuffers(self: RenderObject, ByteLength: number): (buffer, buffer)
	if
		self.PixelBuffer == nil
		or self.ZBuffer == nil
		or self.SyncFrameBufferBytes ~= ByteLength
	then
		const NewPixelBuf = buffer.create(ByteLength)
		const NewZBuf = buffer.create(ByteLength)
		self.PixelBuffer = NewPixelBuf
		self.ZBuffer = NewZBuf
		self.SyncFrameBuffer = NewPixelBuf
		self.SyncFrameBufferBytes = ByteLength
	end
	return self.PixelBuffer :: buffer, self.ZBuffer :: buffer
end

local function areWorkersReady(WorkerActors: { Actor }): boolean
	const Count = #WorkerActors :: number
	if Count <= 0 then
		return false
	end
	for i = 1, Count do
		if WorkerActors[i]:GetAttribute("WorkerReady") ~= true then
			return false
		end
	end
	return true
end

-- Tacks the sun shadows onto the end of the untextured triangles we just staged, and gives back the new count.
-- Needs the BVH (the shadows use its tree for the ground ray) and needs the ORIGINAL storage, not the packed copy.
-- This only gets called on the paths where the main thread stages everything. If the workers stage
-- (too many visible entities) there are no shadows, same as before.
local function addShadows(self: RenderObject, Storage: EcsTypes.EcsStorageTable, VisibleCount: number): number
	const CullBvh = self.CullBvh
	if CullBvh ~= nil then
		Shadows.Stage(CullBvh, Storage, VisibleCount, self.CameraFrame, self.StageScratch, self.StageOutput)
	end
	return self.StageOutput.UntexCount
end

local function uploadSyncClearFrame(self: RenderObject, Width: number, Height: number)
	const ByteLength = Width * Height * 4 :: number
	const ClearBuf, ClearZBuf = ensureFrameBuffers(self, ByteLength)
	buffer.copy(ClearBuf, 0, BufferHelper.EnsureClearTemplate(ByteLength), 0, ByteLength)
	buffer.fill(ClearZBuf, 0, 0, ByteLength)

	debug.profilebegin("QuadRenderer_Composite")
	self.QuadRenderer:Composite(self)
	debug.profileend()
	if self.OnFrameComplete then
		self.OnFrameComplete(self)
	end

	const ActiveImg = self.EditableImage
	if ActiveImg then
		ActiveImg:WritePixelsBuffer(Vector2.zero, self.ImageSize, ClearBuf)
	end

	const ActiveLabel = self.ImageLabel
	if ActiveLabel and ActiveLabel.ImageRectSize ~= self.ImageSize then
		ActiveLabel.ImageRectOffset = Vector2.zero
		ActiveLabel.ImageRectSize = self.ImageSize
	end
end

-- StageStorage is what gets staged (the packed copy when the BVH is on), Storage is the real one
local function rasterizeSynchronously(
	self: RenderObject,
	StageStorage: EcsTypes.EcsStorageTable,
	Storage: EcsTypes.EcsStorageTable,
	EntityCount: number,
	Width: number,
	Height: number
)
	buffer.fill(self.RowWorkDiff, 0, 0, (Height + 1) * 4)
	local UntexCount: number, TexCount: number = RenderEntityStageHelper.StageEntitiesDual(
		StageStorage,
		self.CameraFrame,
		self.StageScratch,
		self.StageOutput,
		EntityCount
	)
	UntexCount = addShadows(self, Storage, EntityCount)
	self.LastStagedTriangleCount = UntexCount + TexCount

	const FrameBytes = Width * Height * 4 :: number
	const SyncBuf, SyncZBuf = ensureFrameBuffers(self, FrameBytes)
	const BandInput = self.SyncBandInput
	BandInput.UntexBuf = self.StageOutput.UntexTris
	BandInput.UntexBytes = UntexCount * UNTEXTURED_STRIDE
	BandInput.TexBuf = self.StageOutput.TexTris
	BandInput.TexBytes = TexCount * TEXTURED_STRIDE
	BandInput.TextureBuffers = self.LoadedTextureBuffers or TextureTable.GetAllCachedBuffers()
	BandInput.TextureWidth = TEXTURE_SIZE
	BandInput.TextureHeight = TEXTURE_SIZE
	BandInput.ActiveWidth = Width
	BandInput.ActiveHeight = Height
	BandInput.BandPixelBuf = SyncBuf
	BandInput.BandZBuf = SyncZBuf
	BandInput.BandStartY = 0
	BandInput.BandEndY = Height - 1
	TileRasterizerMath.RasterizeBandDual(BandInput)

	debug.profilebegin("QuadRenderer_Composite")
	self.QuadRenderer:Composite(self)
	debug.profileend()
	if self.OnFrameComplete then
		self.OnFrameComplete(self)
	end

	const ActiveImg = self.EditableImage
	if ActiveImg then
		ActiveImg:WritePixelsBuffer(Vector2.zero, self.ImageSize, SyncBuf)
	end

	const ActiveLabel = self.ImageLabel
	if ActiveLabel and ActiveLabel.ImageRectSize ~= self.ImageSize then
		ActiveLabel.ImageRectOffset = Vector2.zero
		ActiveLabel.ImageRectSize = self.ImageSize
	end
end

local function handleStageChunkReturned(
	self: RenderObject,
	ChunkIdx: number,
	FrameId: number,
	UntexTris: buffer,
	UntexBounds: buffer,
	UntexCount: number,
	TexTris: buffer,
	TexBounds: buffer,
	TexCount: number,
	ChunkRowDiff: buffer,
	StageElapsed: number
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

	WorkerPartitionHelper.PartitionWorkerBands(
		MasterDiff,
		self.CumulativeWork,
		self.RowToWorker,
		ActiveHeight,
		WorkerCount,
		BandStarts,
		BandEnds,
		self.WorkerBandWeights
	)
	const ScatterReq = self.ScatterReq
	ScatterReq.ChunkCount = self.ExpectedStageChunks
	ScatterReq.ActiveHeight = ActiveHeight
	ScatterReq.WorkerCount = WorkerCount
	WorkerPartitionHelper.ScatterDualChunksToWorkers(ScatterReq)

	RenderWorkerGateway.DispatchTileBands(
		WorkerActors,
		self.WorkerUntexSlices,
		self.WorkerUntexBytes,
		self.WorkerTexSlices,
		self.WorkerTexBytes,
		BandStarts,
		BandEnds,
		FrameId,
		self.ActiveFrameWidth,
		ActiveHeight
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
	BandWidth: number?,
	BandPixelSlice: buffer?,
	BandZSlice: buffer?
)
	if WorkerCpuTime > self.MaxWorkerCpuTime then
		self.MaxWorkerCpuTime = WorkerCpuTime
	end
	if BandStartY ~= nil then
		const Starts: { number }, Ends: { number }, RasterTimes: { number } =
			self.BandStarts, self.BandEnds, self.WorkerRasterCpuTimes
		for WorkerIdx = 1, self.ExpectedWorkers do
			if Starts[WorkerIdx] == BandStartY and Ends[WorkerIdx] == BandEndY then
				RasterTimes[WorkerIdx] = WorkerCpuTime
				break
			end
		end
	end

	if BandStartY ~= nil and BandEndY ~= nil and BandStartY <= BandEndY then
		const ActiveW = BandWidth or self.ActiveFrameWidth
		const FrameBytes = ActiveW * self.ActiveFrameHeight * 4 :: number
		const PixelBuf, ZBuf = ensureFrameBuffers(self, FrameBytes)
		const BandBytes = (BandEndY - BandStartY + 1) * ActiveW * 4 :: number
		const DstOff = BandStartY * ActiveW * 4 :: number

		if BandPixelSlice and buffer.len(BandPixelSlice) >= BandBytes then
			buffer.copy(PixelBuf, DstOff, BandPixelSlice, 0, BandBytes)
		end
		if BandZSlice and buffer.len(BandZSlice) >= BandBytes then
			buffer.copy(ZBuf, DstOff, BandZSlice, 0, BandBytes)
		end
	end

	self.UploadCpuTime += UploadCpuTime
	self.Received += 1
	if self.Received < self.ExpectedWorkers then
		return
	end

	WorkerPartitionHelper.UpdateAdaptiveBandWeights(
		self.WorkerBandWeights,
		self.WorkerRasterCpuTimes,
		self.ExpectedWorkers
	)

	debug.profilebegin("QuadRenderer_Composite")
	self.QuadRenderer:Composite(self)
	debug.profileend()
	if self.OnFrameComplete then
		self.OnFrameComplete(self)
	end

	const ActiveImg = self.EditableImage
	const FinalPixelBuf = self.PixelBuffer
	if ActiveImg and FinalPixelBuf then
		const UploadStart = os.clock() :: number
		ActiveImg:WritePixelsBuffer(Vector2.zero, Vector2.new(self.ActiveFrameWidth, self.ActiveFrameHeight), FinalPixelBuf)
		self.UploadCpuTime += os.clock() - UploadStart
	end

	const ActiveLabel = self.ImageLabel
	const ActiveImageSize = self.ImageSize
	if ActiveLabel and ActiveLabel.ImageRectSize ~= ActiveImageSize then
		ActiveLabel.ImageRectOffset = Vector2.zero
		ActiveLabel.ImageRectSize = ActiveImageSize
	end

	self.Received = 0
	self.FrameInFlight = false
end

-- Functions --

--[=[
	Makes a new renderer with all its staging and band buffers allocated up front.
	@param Options RenderOptions? -- resolution, gui name, aspect matching, storage override
	@return RenderObject
]=]
function Renderer.New(Options: RenderOptions?): RenderObject
	const Opts: RenderOptions = Options or {}
	const HasExplicitSize = Opts.Width ~= nil or Opts.Height ~= nil
	const MatchViewportAspect = if Opts.MatchViewportAspect ~= nil
		then Opts.MatchViewportAspect
		else not HasExplicitSize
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
	const EmptyBuf = buffer.create(0)

	const RawRenderer = {
		ClassName = "Renderer",
		BaseWidth = Width,
		BaseHeight = Height,
		Width = Width,
		Height = Height,
		ImageSize = Vector2.new(Width, Height),
		MatchViewportAspect = MatchViewportAspect,
		GuiName = Opts.GuiName or DEFAULT_GUI_NAME,
		Storage = Opts.Storage,
		Camera = Opts.Camera or CameraService.GetActiveCamera(),
		CameraFrame = {
			Pos = vector.zero,
			Right = vector.create(1, 0, 0),
			Up = vector.create(0, 1, 0),
			Look = vector.create(0, 0, -1),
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
		WarnedNoStorage = false,
		WarnedNoCamera = false,
		CullBvh = nil :: EntityBvh.EntityBvh?,
		WorkerFolder = nil :: Folder?,
		WorkerConnections = {} :: { RBXScriptConnection },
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
		PixelBuffer = nil :: buffer?,
		ZBuffer = nil :: buffer?,
		SyncFrameBuffer = nil :: buffer?,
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
			BandZBuf = nil :: buffer?,
			BandStartY = 0,
			BandEndY = Height - 1,
		},
		QuadRenderer = QuadRenderer.New(),
		OnFrameComplete = nil :: ((self: RenderObject) -> ())?,
	}

	const UntypedRenderer: any = setmetatable(RawRenderer, Renderer)
	return UntypedRenderer :: RenderObject
end

--[=[
	Sets up the display gui, the EditableImage, the worker Actors and the texture sync.
	@param self RenderObject
	@param TargetParent Instance? -- where the gui goes (defaults to LocalPlayer.PlayerGui)
	@param BindWorkers boolean? -- spawn and bind the worker Actors, defaults to true
]=]
function Renderer.Init(self: RenderObject, TargetParent: Instance?, BindWorkers: boolean?)
	if self.Initialized then
		return
	end

	const ShouldBindWorkers = (BindWorkers ~= false) :: boolean
	const ScreenGui: ScreenGui?, ImageLabel: ImageLabel?, EditableImg: EditableImage? =
		RenderWorkerGateway.CreateDisplayGui(TargetParent, self.Width, self.Height, self.GuiName)
	self.ScreenGui = ScreenGui
	self.ImageLabel = ImageLabel
	self.EditableImage = EditableImg

	const Actors: { Actor }, WorkerFolder: Folder?, Connections: { RBXScriptConnection } =
		RenderWorkerGateway.InitializeWorkers(
			ShouldBindWorkers,
			function(
				ChunkIdx: number,
				FrameId: number,
				UntexTris: buffer,
				UntexBounds: buffer,
				UntexCount: number,
				TexTris: buffer,
				TexBounds: buffer,
				TexCount: number,
				ChunkRowDiff: buffer,
				StageElapsed: number
			)
				handleStageChunkReturned(
					self,
					ChunkIdx,
					FrameId,
					UntexTris,
					UntexBounds,
					UntexCount,
					TexTris,
					TexBounds,
					TexCount,
					ChunkRowDiff,
					StageElapsed
				)
			end,
			function(
				FrameId: number,
				WorkerCpuTime: number,
				UploadCpuTime: number,
				BandStartY: number?,
				BandEndY: number?,
				BandWidth: number?,
				BandPixelSlice: buffer?,
				BandZSlice: buffer?
			)
				handleBandReturned(
					self,
					FrameId,
					WorkerCpuTime,
					UploadCpuTime,
					BandStartY,
					BandEndY,
					BandWidth,
					BandPixelSlice,
					BandZSlice
				)
			end,
			function(): (number, EditableImage?)
				return self.CurrentFrame, self.EditableImage
			end
		)

	self.WorkerActors = Actors
	self.WorkerFolder = WorkerFolder
	self.WorkerConnections = Connections
	if ShouldBindWorkers then
		const BoundCamera = self.Camera
		BoundCamera:SetCameraHost(nil)
		BoundCamera:SetCameraView(DEFAULT_CAMERA_VIEW)
	end
	self.LastTextureVersion = TextureTable.GetVersion()
	self.LoadedTextureBuffers = TextureTable.GetAllCachedBuffers()
	self.PendingImageSyncFrames = TEXTURE_SYNC_BROADCAST_FRAMES
	self.PendingTextureSyncFrames = TEXTURE_SYNC_BROADCAST_FRAMES
	self.WarnedNoStorage = false
	self.WarnedNoCamera = false
	self.Initialized = true
end

--[=[
	Runs one frame: camera cache, texture sync, culling, staging and the parallel tile raster.
	@param self RenderObject
	@param StorageOverride EcsTypes.EcsStorageTable? -- ecs storage to draw (falls back to the one from New)
	@param EntityCountOverride number? -- how many entity slots are in use
	@param CameraCFrameOverride CFrame? -- defaults to the bound camera's cframe
	@param CameraFOVOverride number? -- vertical fov in degrees
	@return boolean -- true if the frame went out (or finished synchronously), false if it was skipped
]=]
function Renderer.DrawFrame(
	self: RenderObject,
	StorageOverride: EcsTypes.EcsStorageTable?,
	EntityCountOverride: number?,
	CameraCFrameOverride: CFrame?,
	CameraFOVOverride: number?
): boolean
	if not self.Initialized then
		self:Init(nil, true)
	end

	const Storage = StorageOverride or self.Storage
	if not Storage then
		if not self.WarnedNoStorage then
			self.WarnedNoStorage = true
			warn("[Renderer] No ECS storage provided to DrawFrame.")
		end
		return false
	end

	const ActiveCamera = workspace.CurrentCamera
	const BoundCamera = self.Camera
	const CameraCFrame = CameraCFrameOverride or BoundCamera.CameraCFrame
	const CameraFOV = CameraFOVOverride or BoundCamera.CameraFOV
	if not CameraCFrame or not CameraFOV then
		if not self.WarnedNoCamera then
			self.WarnedNoCamera = true
			warn("[Renderer] No active camera available, skipping frame.")
		end
		return false
	end

	const NowClock = os.clock() :: number
	if self.FrameInFlight and (NowClock - self.LastDispatchClock) < FRAME_IN_FLIGHT_TIMEOUT then
		return false
	end
	self.FrameInFlight = false

	if CameraCFrameOverride == nil and CameraFOVOverride == nil then
		syncViewportAspect(self, ActiveCamera)
	end

	const Width: number, Height: number = self.Width, self.Height
	RenderEntityStageHelper.SyncCameraCache(self, CameraCFrame, CameraFOV, Width, Height)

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
	self.LastStagedTriangleCount = 0

	const MaxSlots = buffer.len(Storage.Settings) // PROPERTIES_STRIDE :: number
	const SceneCount = if EntityCountOverride ~= nil
		then math.clamp(EntityCountOverride, 0, MaxSlots)
		else MaxSlots :: number

	-- with the BVH on we only stage what's in front of the camera, from a packed copy of it
	local StageStorage = Storage
	local EntityCount = SceneCount
	if USE_BVH_CULL and SceneCount > 0 then
		local CullBvh = self.CullBvh
		if CullBvh == nil then
			CullBvh = EntityBvh.new(SceneCount)
			self.CullBvh = CullBvh
		end
		EntityBvh.Update(CullBvh, Storage, SceneCount)
		EntityCount = EntityBvh.Cull(CullBvh, self.CameraFrame)
		StageStorage = EntityBvh.Pack(CullBvh, Storage, EntityCount) :: any
	end

	if EntityCount <= 0 then
		uploadSyncClearFrame(self, Width, Height)
		return true
	end

	const WorkersReady = areWorkersReady(WorkerActors)
	if not WorkersReady then
		rasterizeSynchronously(self, StageStorage, Storage, EntityCount, Width, Height)
		return true
	end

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

	buffer.fill(self.RowWorkDiff, 0, 0, (Height + 1) * 4)
	if EntityCount <= PARALLEL_STAGE_THRESHOLD then
		const StageStart = os.clock() :: number
		local UntexCount: number, TexCount: number = RenderEntityStageHelper.StageEntitiesDual(
			StageStorage,
			self.CameraFrame,
			self.StageScratch,
			self.StageOutput,
			EntityCount
		)
		-- shadows go on after the normal staging, and they grow the untextured count
		UntexCount = addShadows(self, Storage, EntityCount)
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
		WorkerPartitionHelper.PartitionWorkerBands(
			self.RowWorkDiff,
			self.CumulativeWork,
			self.RowToWorker,
			Height,
			ExpectedWorkers,
			BandStarts,
			BandEnds,
			self.WorkerBandWeights
		)
		const ScatterReq = self.ScatterReq
		ScatterReq.ChunkCount = 1
		ScatterReq.ActiveHeight = Height
		ScatterReq.WorkerCount = ExpectedWorkers
		WorkerPartitionHelper.ScatterDualChunksToWorkers(ScatterReq)
		RenderWorkerGateway.DispatchTileBands(
			WorkerActors,
			self.WorkerUntexSlices,
			self.WorkerUntexBytes,
			self.WorkerTexSlices,
			self.WorkerTexBytes,
			BandStarts,
			BandEnds,
			FrameId,
			Width,
			Height
		)
		self.FrameInFlight = true
		self.LastGatherCpuTime = os.clock() - DispatchStart
		return true
	end

	const DispatchedChunks =
		RenderWorkerGateway.DispatchStageChunks(WorkerActors, StageStorage, EntityCount, self.CameraFrame, FrameId) :: number
	self.ExpectedStageChunks = DispatchedChunks
	self.FrameInFlight = DispatchedChunks > 0
	self.LastGatherCpuTime = os.clock() - NowClock
	return true
end

--[=[
	tears down the gui, the EditableImage and the worker Actors, and resets the init flag.
	@param self RenderObject
]=]
function Renderer.Destroy(self: RenderObject)
	self.Initialized = false
	self.FrameInFlight = false
	if #self.WorkerActors > 0 then
		RenderWorkerGateway.BroadcastTargetImage(self.WorkerActors, nil)
	end
	RenderWorkerGateway.ShutdownWorkers(self.WorkerFolder, self.WorkerConnections)
	self.WorkerFolder = nil
	table.clear(self.WorkerActors)
	if self.ScreenGui then
		self.ScreenGui:Destroy()
		self.ScreenGui = nil
		self.ImageLabel = nil
	end
	if self.EditableImage then
		self.EditableImage:Destroy()
		self.EditableImage = nil
	end
	self.QuadRenderer:Destroy()
end

return Renderer