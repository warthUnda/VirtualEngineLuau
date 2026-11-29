--!strict
--!native
--!optimize 2

--[=[
	@class Renderer
	High-performance parallel tile software renderer with SAH BVH frustum culling,
	front-to-back virtual plane subdivision, planar shadows, colored day/night
	lighting, parallel Y-band billboard sprite compositing, and zero-copy worker uploads.
]=]

const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const ConfigsFolder = SharedFolder:WaitForChild("Configs")
const RenderRoot = SharedFolder:WaitForChild("Systems"):WaitForChild("Render")
const ControllerFolder = RenderRoot:WaitForChild("Controller")
const CoreFolder = RenderRoot:WaitForChild("Core")

const RenderConfig = require(ConfigsFolder:WaitForChild("RenderConfig"))
const CameraConfig = require(game:GetService("ReplicatedStorage"):WaitForChild("SharedGameplay"):WaitForChild("Configs"):WaitForChild("CameraConfig"))
const EcsConfigs = require(ConfigsFolder:WaitForChild("EcsConfigs"))
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const CameraService = require(SharedFolder:WaitForChild("SubSystems"):WaitForChild("Camera"):WaitForChild("CameraService"))
const EntityBvh = require(CoreFolder:WaitForChild("EntityBvh"))
const ViewCulling = require(CoreFolder:WaitForChild("ViewCulling"))
const TileRasterizerMath = require(CoreFolder:WaitForChild("TileRasterizerMath"))
const TextureTable = require(RenderRoot:WaitForChild("Texture"):WaitForChild("TextureTable"))
const RenderEntityStageHelper = require(ControllerFolder:WaitForChild("RenderEntityStageHelper"))
const RenderWorkerGateway = require(ControllerFolder:WaitForChild("RenderWorkerGateway"))
const WorkerPartitionHelper = require(ControllerFolder:WaitForChild("WorkerPartitionHelper"))
const RendererStateHelper = require(ControllerFolder:WaitForChild("RendererStateHelper"))
const RendererSyncHelper = require(ControllerFolder:WaitForChild("RendererSyncHelper"))
const RendererFrameHelper = require(ControllerFolder:WaitForChild("RendererFrameHelper"))
const QuadRenderer = require(script:WaitForChild("QuadRenderer"))

const PROPERTIES_STRIDE = EcsConfigs.SettingsStride :: number
const FRAME_IN_FLIGHT_TIMEOUT = RenderConfig.FrameInFlightTimeout :: number
const TEXTURE_SYNC_BROADCAST_FRAMES = RenderConfig.TextureSyncBroadcastFrames :: number
const PARALLEL_STAGE_THRESHOLD = RenderConfig.ParallelStageEntityThreshold :: number
const DEFAULT_CAMERA_VIEW = CameraConfig.DefaultCameraView :: string

export type RenderOptions = {
	Width: number?, Height: number?, GuiName: string?,
	Storage: EcsTypes.EcsStorageTable?, MatchViewportAspect: boolean?,
	Camera: CameraService.CameraObject?,
	ResolutionScaleProvider: (() -> number)?,
	OnControllerFeedback: ((RenderCpuSeconds: number) -> ())?,
}

export type RenderObject = {
	ClassName: string, GuiName: string,
	BaseWidth: number, BaseHeight: number, Width: number, Height: number,
	ImageSize: Vector2, MatchViewportAspect: boolean, ResolutionScale: number,
	ResolutionScaleProvider: (() -> number)?,
	OnControllerFeedback: ((RenderCpuSeconds: number) -> ())?,
	Storage: EcsTypes.EcsStorageTable?, Camera: CameraService.CameraObject,
	CameraFrame: RenderEntityStageHelper.CameraFrame,
	ScreenGui: ScreenGui?, ImageLabel: ImageLabel?, EditableImage: EditableImage?,
	Initialized: boolean, FrameInFlight: boolean, CurrentFrame: number,
	ActiveFrameWidth: number, ActiveFrameHeight: number,
	PrevDirtyMinY: number, PrevDirtyMaxY: number,
	LastGatherCpuTime: number, MaxStageCpuTime: number, MaxWorkerCpuTime: number, UploadCpuTime: number,
	LastStagedTriangleCount: number, CullBvh: EntityBvh.EntityBvh?,
	WorkerFolder: Folder?, WorkerConnections: { RBXScriptConnection }, WorkerActors: { Actor },
	ScatterReq: WorkerPartitionHelper.ScatterRequest,
	StageScratch: RenderEntityStageHelper.StageScratch,
	StageOutput: RenderEntityStageHelper.StageOutput,
	RowWorkDiff: buffer, PixelBuffer: buffer?, ZBuffer: buffer?,
	SyncBandInput: TileRasterizerMath.BandRenderInput,
	QuadRenderer: QuadRenderer.QuadRenderer,
	OnFrameComplete: ((self: RenderObject) -> ())?,
	Init: (self: RenderObject, TargetParent: Instance?, BindWorkers: boolean?) -> (),
	DrawFrame: (
		self: RenderObject, StorageOverride: EcsTypes.EcsStorageTable?,
		EntityCountOverride: number?, CameraCFrameOverride: CFrame?, CameraFOVOverride: number?
	) -> boolean,
	Destroy: (self: RenderObject) -> (),
	[string]: any,
}

local Renderer = {}
Renderer.__index = Renderer

local function areWorkersReady(WorkerActors: { Actor }): boolean
	const Count = #WorkerActors :: number
	if Count <= 0 then return false end
	for i = 1, Count do
		if WorkerActors[i]:GetAttribute("WorkerReady") ~= true then return false end
	end
	return true
end

function Renderer.New(Options: RenderOptions?): RenderObject
	return (setmetatable(RendererStateHelper.CreateState(Options or {}), Renderer) :: any) :: RenderObject
end

function Renderer.Init(self: RenderObject, TargetParent: Instance?, BindWorkers: boolean?)
	if self.Initialized then return end
	const ShouldBindWorkers = (BindWorkers ~= false) :: boolean
	self.ScreenGui, self.ImageLabel, self.EditableImage =
		RenderWorkerGateway.CreateDisplayGui(TargetParent, self.Width, self.Height, self.GuiName)

	self.WorkerActors, self.WorkerFolder, self.WorkerConnections = RenderWorkerGateway.InitializeWorkers(
		ShouldBindWorkers,
		function(ChunkIdx, FrameId, UntexTris, UntexBounds, UntexCount, TexTris, TexBounds, TexCount, ChunkRowDiff, StageElapsed)
			RendererFrameHelper.HandleStageChunkReturned(
				self, ChunkIdx, FrameId, UntexTris, UntexBounds, UntexCount, TexTris, TexBounds, TexCount, ChunkRowDiff, StageElapsed
			)
		end,
		function(FrameId, WorkerCpuTime, UploadCpuTime, BandStartY, BandEndY, WorkerIdx, TileSecs, SpriteSecs, CacheHits, CacheMisses)
			RendererFrameHelper.HandleBandReturned(self, FrameId, WorkerCpuTime, UploadCpuTime, BandStartY, BandEndY, WorkerIdx, TileSecs, SpriteSecs, CacheHits, CacheMisses)
		end,
		function(): (number, EditableImage?)
			return self.CurrentFrame, self.EditableImage
		end
	)

	if ShouldBindWorkers then
		self.Camera:SetCameraHost(nil)
		self.Camera:SetCameraView(DEFAULT_CAMERA_VIEW)
	end
	self.LastTextureVersion = TextureTable.GetVersion()
	self.LoadedTextureBuffers = TextureTable.GetAllCachedBuffers()
	self.PendingImageSyncFrames, self.PendingTextureSyncFrames = TEXTURE_SYNC_BROADCAST_FRAMES, TEXTURE_SYNC_BROADCAST_FRAMES
	self.WarnedNoStorage, self.WarnedNoCamera, self.Initialized = false, false, true
end

function Renderer.DrawFrame(
	self: RenderObject, StorageOverride: EcsTypes.EcsStorageTable?,
	EntityCountOverride: number?, CameraCFrameOverride: CFrame?, CameraFOVOverride: number?
): boolean
	if not self.Initialized then self:Init(nil, true) end
	const Storage = StorageOverride or self.Storage
	if not Storage then
		if not self.WarnedNoStorage then self.WarnedNoStorage = true; warn("[Renderer] No ECS storage provided to DrawFrame.") end
		return false
	end

	const CameraCFrame = CameraCFrameOverride or self.Camera.CameraCFrame
	const CameraFOV = CameraFOVOverride or self.Camera.CameraFOV
	if not CameraCFrame or not CameraFOV then
		if not self.WarnedNoCamera then self.WarnedNoCamera = true; warn("[Renderer] No active camera available, skipping frame.") end
		return false
	end

	const NowClock = os.clock() :: number
	if self.FrameInFlight then
		if (NowClock - self.LastDispatchClock) < FRAME_IN_FLIGHT_TIMEOUT then return false end
		self.FrameInFlight = false
		self.PrevDirtyMinY, self.PrevDirtyMaxY = 0, self.Height - 1
	end

	if CameraCFrameOverride == nil and CameraFOVOverride == nil then
		RendererSyncHelper.SyncViewportAndScale(self, workspace.CurrentCamera)
	end

	const Width: number, Height: number = self.Width, self.Height
	RendererSyncHelper.SyncCameraCache(self, CameraCFrame, CameraFOV, Width, Height)

	const WorkerActors = self.WorkerActors
	const ExpectedWorkers = #WorkerActors :: number
	const FrameId = self.CurrentFrame + 1 :: number
	self.CurrentFrame, self.ActiveFrameWidth, self.ActiveFrameHeight = FrameId, Width, Height
	self.Received, self.StagedReceived, self.ExpectedWorkers = 0, 0, ExpectedWorkers
	self.LastDispatchClock = NowClock
	self.LastGatherCpuTime, self.MaxStageCpuTime, self.MaxWorkerCpuTime, self.UploadCpuTime = 0, 0, 0, 0
	self.LastStagedTriangleCount = 0

	const MaxSlots = buffer.len(Storage.Settings) // PROPERTIES_STRIDE :: number
	const SceneCount = if EntityCountOverride ~= nil then math.clamp(EntityCountOverride, 0, MaxSlots) else MaxSlots :: number

	local StageStorage: EcsTypes.EcsStorageTable = Storage
	local RawVisibleCount, PackedCount = SceneCount, SceneCount
	if RenderConfig.UseBvhCulling and SceneCount > 0 then
		local CullBvh = self.CullBvh
		if CullBvh == nil then
			CullBvh = EntityBvh.new(SceneCount)
			self.CullBvh = CullBvh
		end
		EntityBvh.Update(CullBvh, Storage, SceneCount)
		RawVisibleCount = EntityBvh.Cull(CullBvh, self.CameraFrame)
		const PackedStorage, ExpandedCount = ViewCulling.PackFrontToBack(CullBvh, Storage, RawVisibleCount, self.CameraFrame)
		StageStorage, PackedCount = PackedStorage :: any, ExpandedCount
	end

	buffer.fill(self.RowWorkDiff, 0, 0, (Height + 1) * 4)
	const SpriteSlice: buffer, SpriteCount: number = self.QuadRenderer:StageSpritesToBuffer(self, self.RowWorkDiff)
	const WorkersReady = areWorkersReady(WorkerActors)

	if PackedCount <= 0 and SpriteCount <= 0 then
		self.LastGatherCpuTime = os.clock() - NowClock
		RendererSyncHelper.UploadEmptySceneClear(self, Width, Height, WorkersReady)
		return true
	end
	if not WorkersReady then
		self.LastGatherCpuTime = os.clock() - NowClock
		RendererSyncHelper.RasterizeSynchronously(self, StageStorage, Storage, PackedCount, RawVisibleCount, SpriteSlice, SpriteCount, Width, Height)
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

	if PackedCount <= PARALLEL_STAGE_THRESHOLD then
		self.LastGatherCpuTime = os.clock() - NowClock
		RendererFrameHelper.DispatchLocalStageBands(
			self, StageStorage, Storage, PackedCount, RawVisibleCount, SpriteSlice, SpriteCount, FrameId, Width, Height, ExpectedWorkers
		)
		return true
	end

	self.ActiveSpriteSlice, self.ActiveSpriteCount = SpriteSlice, SpriteCount
	self.RawVisibleCount, self.ActiveSceneStorage = RawVisibleCount, Storage
	const DispatchedChunks = RenderWorkerGateway.DispatchStageChunks(WorkerActors, StageStorage, PackedCount, self.CameraFrame, FrameId) :: number
	self.ExpectedStageChunks, self.FrameInFlight = DispatchedChunks, DispatchedChunks > 0
	self.LastGatherCpuTime = os.clock() - NowClock
	return true
end

function Renderer.Destroy(self: RenderObject)
	self.Initialized, self.FrameInFlight = false, false
	if #self.WorkerActors > 0 then RenderWorkerGateway.BroadcastTargetImage(self.WorkerActors, nil) end
	RenderWorkerGateway.ShutdownWorkers(self.WorkerFolder, self.WorkerConnections)
	self.WorkerFolder = nil
	table.clear(self.WorkerActors)
	if self.ScreenGui then self.ScreenGui:Destroy(); self.ScreenGui, self.ImageLabel = nil, nil end
	if self.EditableImage then self.EditableImage:Destroy(); self.EditableImage = nil end
	self.QuadRenderer:Destroy()
end

return Renderer
