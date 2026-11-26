--!strict
--!native
--!optimize 2

--[=[
	@class RenderWorkerGateway
	Actor transport gateway for display GUI creation, worker message binding, weighted front-to-back
	Pass-1 stage chunk dispatch (with slice buffer reuse), and Pass-2 tile band dispatch/upload.
]=]

-- Services --
const Players = game:GetService("Players")
const ReplicatedStorage = game:GetService("ReplicatedStorage")
const AssetService = game:GetService("AssetService")

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")

-- Libraries --
const SystemsConfigs = require(SharedFolder:WaitForChild("SystemsConfigs"))
const ECSMain = require(SharedFolder:WaitForChild("ECSMain"))
const RenderMath = require(SharedFolder:WaitForChild("Utilities"):WaitForChild("Render"):WaitForChild("Core"):WaitForChild("RenderMath"))
const WorkerPartitionHelper = require(script.Parent:WaitForChild("WorkerPartitionHelper"))

-- Configs --
const TEXTURE_SIZE = SystemsConfigs.TextureSize :: number
const SCRIPTABLE_CAMERA_PARK_POSITION = SystemsConfigs.ScriptableCameraParkPosition :: Vector3
const IMAGE_LABEL_NAME = SystemsConfigs.RendererImageLabelName :: string
const COMPONENT_STRIDE = SystemsConfigs.ECSComponentStride :: number
const DIRECTION_STRIDE = SystemsConfigs.ECSDirectionStride :: number
const VISUAL_STRIDE = SystemsConfigs.ECSVisualStride :: number
const PROPERTIES_STRIDE = SystemsConfigs.ECSPropertiesStride :: number
const MAX_WORKER_SLOTS = SystemsConfigs.MaxWorkerSlots :: number
const STAGE_CHUNK_BUCKET_ENTITIES = 64 :: number

-- Tables --
const StageChunkCounts = table.create(MAX_WORKER_SLOTS, 0) :: { number }
const CachedStageChunkCap = table.create(MAX_WORKER_SLOTS, 0) :: { number }
const CachedPosSlices = {} :: { buffer }
const CachedSizeSlices = {} :: { buffer }
const CachedDirSlices = {} :: { buffer }
const CachedVisSlices = {} :: { buffer }
const CachedPropSlices = {} :: { buffer }
local RenderWorkerGateway = {}

-- Functions --
-- ============================================================================
-- 1. DISPLAY GUI CREATION & PARALLEL WORKER ACTOR TRANSPORT
-- ============================================================================

--[=[
	Creates the renderer `ScreenGui`, `ImageLabel`, and `EditableImage` viewport target.
	@param TargetParent Instance? -- Optional parent instance (defaults to LocalPlayer.PlayerGui).
	@param Width number -- Initial viewport width in pixels.
	@param Height number -- Initial viewport height in pixels.
	@param GuiName string -- Name assigned to the created ScreenGui.
	@return (ScreenGui, ImageLabel, EditableImage) -- Created display GUI instances.
]=]
function RenderWorkerGateway.CreateDisplayGui(
	TargetParent: Instance?,
	Width: number,
	Height: number,
	GuiName: string
): (ScreenGui, ImageLabel, EditableImage)
	const LocalPlayer = Players.LocalPlayer :: Player
	const ResolvedParent: Instance = TargetParent or LocalPlayer:WaitForChild("PlayerGui")

	if TargetParent == nil then
		const LegacyGui = ResolvedParent:FindFirstChild("ScreenGui")
		if LegacyGui and LegacyGui:IsA("ScreenGui") then
			LegacyGui.Enabled = false
		end
	end

	const CreatedGui = Instance.new("ScreenGui")
	CreatedGui.Name = GuiName
	CreatedGui.IgnoreGuiInset = true
	CreatedGui.ResetOnSpawn = false
	CreatedGui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
	CreatedGui.Enabled = true

	const CreatedLabel = Instance.new("ImageLabel")
	CreatedLabel.Name = IMAGE_LABEL_NAME
	CreatedLabel.AnchorPoint = Vector2.zero
	CreatedLabel.Position = UDim2.fromScale(0, 0)
	CreatedLabel.Size = UDim2.fromScale(1, 1)
	CreatedLabel.BackgroundTransparency = 1
	CreatedLabel.BorderSizePixel = 0
	CreatedLabel.ImageRectOffset = Vector2.zero
	CreatedLabel.ImageRectSize = Vector2.new(Width, Height)
	CreatedLabel.Parent = CreatedGui

	const EditableImg = AssetService:CreateEditableImage({ Size = Vector2.new(Width, Height) }) :: EditableImage
	CreatedLabel.ImageContent = Content.fromObject(EditableImg) :: Content
	CreatedGui.Parent = ResolvedParent

	return CreatedGui, CreatedLabel, EditableImg
end

--[=[
	Binds `Controller` Actor message listeners for Pass-1 staged geometry and Pass-2 rendered bands.
	@param BindWorkers boolean -- When false, returns an empty actor list without binding Actor listeners.
	@param OnStageReturned (number, number, buffer, buffer, number, buffer, buffer, number, buffer, number) -> () -- Pass-1 chunk callback.
	@param OnBandReturned (number, number, number, number?, number?, number?) -> () -- Pass-2 band completion callback.
	@param GetActiveFrameAndImage () -> (number, EditableImage?) -- Accessor returning active frame ID and target EditableImage.
	@return { Actor } -- Discovered parallel worker Actors (empty when BindWorkers is false).
]=]
function RenderWorkerGateway.InitializeWorkers(
	BindWorkers: boolean,
	OnStageReturned: (
		ChunkIdx: number, FrameId: number,
		UntexTris: buffer, UntexBounds: buffer, UntexCount: number,
		TexTris: buffer, TexBounds: buffer, TexCount: number,
		RowWorkDiff: buffer, StageElapsed: number
	) -> (),
	OnBandReturned: (FrameId: number, WorkerCpuTime: number, UploadCpuTime: number, BandStartY: number?, BandEndY: number?, WorkerIdx: number?) -> (),
	GetActiveFrameAndImage: () -> (number, EditableImage?)
): { Actor }
	if not BindWorkers then
		return {}
	end

	const LocalPlayer = Players.LocalPlayer :: Player
	const PlayerScripts = LocalPlayer:WaitForChild("PlayerScripts")
	const SelfActor = PlayerScripts:WaitForChild("Controller") :: Actor
	const WorkerActors = (PlayerScripts:WaitForChild("WorkerFolder"):GetChildren() :: any) :: { Actor }

	task.spawn(function()
		const ActiveCamera = workspace.CurrentCamera
		if ActiveCamera then
			ActiveCamera.CameraType = Enum.CameraType.Scriptable
			ActiveCamera.CFrame = CFrame.new(SCRIPTABLE_CAMERA_PARK_POSITION)
		end
	end)

	SelfActor:BindToMessage("Return Staged Geometry", OnStageReturned)

	SelfActor:BindToMessage(
		"Return Render Calculations",
		function(
			BandPixelSlice: buffer,
			FrameId: number,
			BandStartY: number,
			BandEndY: number,
			BandWidth: number,
			WorkerComputeSeconds: number?,
			WorkerUploadSeconds: number?,
			WorkerIdx: number?
		)
			const ActiveFrameId: number, ActiveImg: EditableImage? = GetActiveFrameAndImage()
			if FrameId ~= ActiveFrameId then
				return
			end

			local UploadElapsed = (WorkerUploadSeconds or 0) :: number
			if ActiveImg and BandStartY <= BandEndY and buffer.len(BandPixelSlice) > 0 then
				const UploadStart = os.clock() :: number
				const BandHeight = BandEndY - BandStartY + 1 :: number
				ActiveImg:WritePixelsBuffer(Vector2.new(0, BandStartY), Vector2.new(BandWidth, BandHeight), BandPixelSlice)
				UploadElapsed += os.clock() - UploadStart
			end
			OnBandReturned(FrameId, (WorkerComputeSeconds or 0) :: number, UploadElapsed, BandStartY, BandEndY, WorkerIdx)
		end
	)

	return WorkerActors
end

--[=[
	Broadcasts the target EditableImage reference to all parallel worker Actors for direct band upload.
	@param WorkerActors { Actor } -- Target parallel worker Actor list.
	@param TargetImage EditableImage? -- Target EditableImage instance (passed by reference with zero pixel copy).
]=]
function RenderWorkerGateway.BroadcastTargetImage(
	WorkerActors: { Actor },
	TargetImage: EditableImage?
)
	for _, TargetActor: Actor in ipairs(WorkerActors) do
		TargetActor:SendMessage("Set Target Image", TargetImage)
	end
end

--[=[
	Broadcasts decoded texture buffers to all parallel worker Actors.
	@param WorkerActors { Actor } -- Target parallel worker Actor list.
	@param LoadedTextureBuffers { [number]: buffer } -- Map of TextureId to RGBA texel buffers.
]=]
function RenderWorkerGateway.BroadcastTextures(
	WorkerActors: { Actor },
	LoadedTextureBuffers: { [number]: buffer }
)
	for _, TargetActor: Actor in ipairs(WorkerActors) do
		TargetActor:SendMessage("Set Texture Table", LoadedTextureBuffers, TEXTURE_SIZE, TEXTURE_SIZE)
	end
end

--[=[
	Dispatches weighted contiguous front-to-back ECS entity chunks across parallel workers for Pass 1.
	@param WorkerActors { Actor } -- Target parallel worker Actor list.
	@param Storage ECSMain.ECSStorage -- Source render ECS storage.
	@param EntityCount number -- Total active entities to slice across workers.
	@param Cam RenderMath.CameraFrame -- Active camera basis and projection frustum data.
	@param FrameId number -- Monotonic frame identifier.
	@return number -- Number of stage chunks dispatched.
]=]
function RenderWorkerGateway.DispatchStageChunks(
	WorkerActors: { Actor },
	Storage: ECSMain.ECSStorage,
	EntityCount: number,
	Cam: RenderMath.CameraFrame,
	FrameId: number
): number
	const WorkerCount = #WorkerActors :: number
	if WorkerCount <= 0 or EntityCount <= 0 then
		return 0
	end

	const PosBuf = Storage.PositionData.GetData() :: buffer
	const SizeBuf = Storage.SizeData.GetData() :: buffer
	const DirBuf = Storage.DirectionsData.GetData() :: buffer
	const VisBuf = Storage.VisualData.GetData() :: buffer
	const PropBuf = Storage.PropertiesData.GetData() :: buffer

	const DispatchedChunks = WorkerPartitionHelper.ComputeStageChunkCounts(EntityCount, WorkerCount, StageChunkCounts) :: number
	local StartIdx = 0 :: number

	for i = 1, DispatchedChunks do
		const ChunkCount = StageChunkCounts[i] :: number
		const CompBytes = ChunkCount * COMPONENT_STRIDE :: number
		const DirBytes = ChunkCount * DIRECTION_STRIDE :: number
		const VisBytes = ChunkCount * VISUAL_STRIDE :: number
		const PropBytes = ChunkCount * PROPERTIES_STRIDE :: number

		const BucketCount = ((ChunkCount + STAGE_CHUNK_BUCKET_ENTITIES - 1) // STAGE_CHUNK_BUCKET_ENTITIES) * STAGE_CHUNK_BUCKET_ENTITIES :: number
		const PrevCap = CachedStageChunkCap[i] :: number
		if PrevCap < ChunkCount or PrevCap > BucketCount * 2 then
			CachedStageChunkCap[i] = BucketCount
			CachedPosSlices[i] = buffer.create(BucketCount * COMPONENT_STRIDE)
			CachedSizeSlices[i] = buffer.create(BucketCount * COMPONENT_STRIDE)
			CachedDirSlices[i] = buffer.create(BucketCount * DIRECTION_STRIDE)
			CachedVisSlices[i] = buffer.create(BucketCount * VISUAL_STRIDE)
			CachedPropSlices[i] = buffer.create(BucketCount * PROPERTIES_STRIDE)
		end
		const PosSlice = CachedPosSlices[i]
		const SizeSlice = CachedSizeSlices[i]
		const DirSlice = CachedDirSlices[i]
		const VisSlice = CachedVisSlices[i]
		const PropSlice = CachedPropSlices[i]

		buffer.copy(PosSlice, 0, PosBuf, StartIdx * COMPONENT_STRIDE, CompBytes)
		buffer.copy(SizeSlice, 0, SizeBuf, StartIdx * COMPONENT_STRIDE, CompBytes)
		buffer.copy(DirSlice, 0, DirBuf, StartIdx * DIRECTION_STRIDE, DirBytes)
		buffer.copy(VisSlice, 0, VisBuf, StartIdx * VISUAL_STRIDE, VisBytes)
		buffer.copy(PropSlice, 0, PropBuf, StartIdx * PROPERTIES_STRIDE, PropBytes)

		WorkerActors[i]:SendMessage(
			"Stage Entities",
			i,
			PosSlice, SizeSlice, DirSlice, VisSlice, PropSlice, ChunkCount,
			Cam, FrameId
		)
		StartIdx += ChunkCount
	end

	return DispatchedChunks
end

--[=[
	Dispatches scattered dual-stream triangle slices and equal-cost screen bands to parallel workers.
	@param WorkerActors { Actor } -- Target parallel worker Actor list.
	@param UntexSlices { buffer } -- Per-worker untextured triangle stream buffers.
	@param UntexBytes { number } -- Per-worker untextured payload byte lengths.
	@param TexSlices { buffer } -- Per-worker textured triangle stream buffers.
	@param TexBytes { number } -- Per-worker textured payload byte lengths.
	@param BandStarts { number } -- Per-worker inclusive starting scanline Y indices.
	@param BandEnds { number } -- Per-worker inclusive ending scanline Y indices.
	@param FrameId number -- Monotonic frame identifier.
	@param ActiveWidth number -- Active frame width in pixels.
	@param ActiveHeight number -- Active frame height in pixels.
]=]
function RenderWorkerGateway.DispatchTileBands(
	WorkerActors: { Actor },
	UntexSlices: { buffer },
	UntexBytes: { number },
	TexSlices: { buffer },
	TexBytes: { number },
	BandStarts: { number },
	BandEnds: { number },
	FrameId: number,
	ActiveWidth: number,
	ActiveHeight: number
)
	for i, TargetActor: Actor in ipairs(WorkerActors) do
		TargetActor:SendMessage(
			"Execute Rendering",
			UntexSlices[i],
			UntexBytes[i],
			TexSlices[i],
			TexBytes[i],
			FrameId,
			BandStarts[i],
			BandEnds[i],
			ActiveWidth,
			ActiveHeight,
			i
		)
	end
end

return RenderWorkerGateway
