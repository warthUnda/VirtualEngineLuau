--!strict
--!optimize 2

--[=[
	@class RendererLifecycleHelper
	Manages `RenderObject` construction (`New`), worker/GUI initialization (`Init`),
	and resource teardown (`Destroy`) for `Renderer`.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const ConfigsFolder = SharedFolder:WaitForChild("Configs")
const SharedRenderRoot = SharedFolder:WaitForChild("Systems"):WaitForChild("Render")
const ClientFolder = script.Parent.Parent.Parent.Parent
const RenderRoot = script.Parent.Parent
const CullingFolder = RenderRoot:WaitForChild("Culling")
const GeometryFolder = RenderRoot:WaitForChild("Geometry")
const RasterizerFolder = RenderRoot:WaitForChild("Rasterizer")

-- Libraries --
const RenderConfig = require(ConfigsFolder:WaitForChild("RenderConfig"))
const CameraConfig =
	require(ReplicatedStorage:WaitForChild("SharedGameplay"):WaitForChild("Configs"):WaitForChild("CameraConfig"))
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const CameraService =
	require(ClientFolder:WaitForChild("SubSystems"):WaitForChild("Camera"):WaitForChild("CameraService"))
const EntityBvh = require(SharedRenderRoot:WaitForChild("Culling"):WaitForChild("EntityBvh"))
const TileRasterizerMath = require(RasterizerFolder:WaitForChild("TileRasterizerMath"))
const Texture = require(RenderRoot:WaitForChild("Texture"))
const RenderEntityStageHelper =
	require(GeometryFolder:WaitForChild("RenderStage"):WaitForChild("RenderEntityStageHelper"))
const RenderWorkerGateway = require(RasterizerFolder:WaitForChild("RenderWorkerGateway"))
const RasterInfoBuffer = require(RasterizerFolder:WaitForChild("RasterInfoBuffer"))
const WorkerPartitionHelper = require(RasterizerFolder:WaitForChild("WorkerPartitionHelper"))
const QuadRenderer = require(RenderRoot:WaitForChild("QuadRenderer"))
const Renderer = require(script.Parent)
const RendererStateHelper = require(script.Parent:WaitForChild("RendererStateHelper"))
const RendererCallbackHelper = require(script.Parent:WaitForChild("RendererCallbackHelper"))

-- Configs --
const TEXTURE_SYNC_BROADCAST_FRAMES = RenderConfig.TextureSyncBroadcastFrames :: number
const DEFAULT_CAMERA_VIEW = CameraConfig.DefaultCameraView :: string

export type RenderOptions = {
	Width: number?,
	Height: number?,
	GuiName: string?,
	Storage: EcsTypes.EcsStorageTable?,
	MatchViewportAspect: boolean?,
	TargetFps: number?,
	Camera: CameraService.CameraObject?,
	ResolutionScaleProvider: (() -> number)?,
	OnControllerFeedback: ((RenderCpuSeconds: number) -> ())?,
}

export type RenderObject = {
	ClassName: string,
	GuiName: string,
	BaseWidth: number,
	BaseHeight: number,
	Width: number,
	Height: number,
	ImageSize: Vector2,
	MatchViewportAspect: boolean,
	ResolutionScale: number,
	ResolutionScaleProvider: (() -> number)?,
	OnControllerFeedback: ((RenderCpuSeconds: number) -> ())?,
	Storage: EcsTypes.EcsStorageTable?,
	Camera: CameraService.CameraObject,
	CameraFrame: RenderEntityStageHelper.CameraFrame,
	ScreenGui: ScreenGui?,
	ImageLabel: ImageLabel?,
	EditableImage: EditableImage?,
	ScanlineOverlay: ImageLabel?,
	ScanlineImage: EditableImage?,
	Initialized: boolean,
	FrameInFlight: boolean,
	TargetFps: number,
	MinFrameInterval: number,
	NextRenderClock: number,
	CurrentFrame: number,
	ActiveFrameWidth: number,
	ActiveFrameHeight: number,
	PrevDirtyMinY: number,
	PrevDirtyMaxY: number,
	LastGatherCpuTime: number,
	MaxStageCpuTime: number,
	MaxWorkerCpuTime: number,
	UploadCpuTime: number,
	LastStagedTriangleCount: number,
	CullBvh: EntityBvh.EntityBvh?,
	WorkerFolder: Folder?,
	PrepActor: Actor?,
	WorkerConnections: { RBXScriptConnection },
	WorkerActors: { Actor },
	ScatterReq: WorkerPartitionHelper.ScatterRequest,
	StageScratch: RenderEntityStageHelper.StageScratch,
	StageOutput: RenderEntityStageHelper.StageOutput,
	RowWorkDiff: buffer,
	RasterInfo: RasterInfoBuffer.InfoBuffer,
	PixelBuffer: buffer?,
	FieldPixelBuffer: buffer?,
	CompositeBuffer: buffer?,
	CompositeNeedsSeed: boolean,
	ZBuffer: buffer?,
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
	[string]: any,
}

-- Tables --
local RendererLifecycleHelper = {
	DrawFrame = Renderer.DrawFrame,
}
RendererLifecycleHelper.__index = RendererLifecycleHelper

-- Functions --
-- ============================================================================
-- 1. RENDERER INSTANCE LIFECYCLE
-- ============================================================================

--[=[
	Constructs a new `RenderObject` with preallocated zero-churn buffers.
	@param Options RenderOptions? -- Optional renderer configuration overrides.
	@return RenderObject -- Initialized renderer instance.
]=]
function RendererLifecycleHelper.New(Options: RenderOptions?): RenderObject
	const State = RendererStateHelper.CreateState(Options or {})
	return (setmetatable(State, RendererLifecycleHelper) :: any) :: RenderObject
end

--[=[
	Creates the display `ScreenGui`/`EditableImage` and initializes parallel worker `Actor`s.
	@param self RenderObject -- Renderer instance.
	@param TargetParent Instance? -- Optional GUI parent override (defaults to `PlayerGui`).
	@param BindWorkers boolean? -- Set false for headless synchronous tests.
]=]
function RendererLifecycleHelper.Init(self: RenderObject, TargetParent: Instance?, BindWorkers: boolean?)
	if self.Initialized then
		return
	end
	const ShouldBindWorkers = (BindWorkers ~= false) :: boolean
	self.ScreenGui, self.ImageLabel, self.EditableImage, self.ScanlineOverlay, self.ScanlineImage =
		RenderWorkerGateway.CreateDisplayGui(TargetParent, self.Width, self.Height, self.GuiName)

	self.WorkerActors, self.WorkerFolder, self.WorkerConnections = RenderWorkerGateway.InitializeWorkers(
		ShouldBindWorkers,
		function(
			FrameId,
			WorkerCpuTime,
			UploadCpuTime,
			WorkerIdx,
			BandStartY,
			BandEndY,
			BandInfoSlice,
			StageElapsed,
			TriCount,
			GatherElapsed,
			BandPixelSlice
		)
			RendererCallbackHelper.OnBandReturned(
				self,
				FrameId,
				WorkerCpuTime,
				UploadCpuTime,
				WorkerIdx,
				BandStartY,
				BandEndY,
				BandInfoSlice,
				StageElapsed,
				TriCount,
				GatherElapsed,
				BandPixelSlice
			)
		end,
		function(): (number, EditableImage?)
			return self.CurrentFrame, self.EditableImage
		end
	)

	self.PrepActor = if self.WorkerFolder then self.WorkerFolder:FindFirstChild("RenderPrepWorker") :: Actor? else nil
	self.LastPrepStorage, self.LastPrepCount, self.LastPrepRevision = nil, -1, -1

	if ShouldBindWorkers then
		self.Camera:SetCameraHost(nil)
		self.Camera:SetCameraView(DEFAULT_CAMERA_VIEW)
	end
	self.LastTextureVersion = Texture.GetVersion()
	self.LoadedTextureBuffers = Texture.GetAllCachedBuffers()
	self.PendingImageSyncFrames, self.PendingTextureSyncFrames =
		TEXTURE_SYNC_BROADCAST_FRAMES, TEXTURE_SYNC_BROADCAST_FRAMES
	self.Initialized = true
end

--[=[
	Shuts down worker `Actor`s and destroys GUI, `EditableImage`, and sprite resources.
	@param self RenderObject -- Renderer instance.
]=]
function RendererLifecycleHelper.Destroy(self: RenderObject)
	self.Initialized, self.FrameInFlight, self.NextRenderClock = false, false, 0
	if #self.WorkerActors > 0 then
		RenderWorkerGateway.BroadcastTargetImage(self.WorkerActors, nil)
	end
	RenderWorkerGateway.ShutdownWorkers(self.WorkerFolder, self.WorkerConnections)
	self.WorkerFolder, self.PrepActor, self.WorkersReadyCache = nil, nil, false
	self.LastPrepStorage, self.LastPrepCount, self.LastPrepRevision = nil, -1, -1
	table.clear(self.WorkerActors)
	if self.ScreenGui then
		self.ScreenGui:Destroy()
		self.ScreenGui, self.ImageLabel, self.ScanlineOverlay = nil, nil, nil
	end
	if self.EditableImage then
		self.EditableImage:Destroy()
		self.EditableImage = nil
	end
	if self.ScanlineImage then
		self.ScanlineImage:Destroy()
		self.ScanlineImage = nil
	end
	self.QuadRenderer:Destroy()
end

return RendererLifecycleHelper
