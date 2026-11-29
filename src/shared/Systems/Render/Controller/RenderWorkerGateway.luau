--!strict
--!native
--!optimize 2

--[=[
	@class RenderWorkerGateway
	ScreenGui + `EditableImage` host creation, parallel worker `Actor` lifecycle,
	and bucketed zero-churn message dispatch.
]=]

const Players = game:GetService("Players") :: Players
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage
const AssetService = game:GetService("AssetService") :: AssetService

const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const ConfigsFolder = SharedFolder:WaitForChild("Configs")
const RenderRoot = SharedFolder:WaitForChild("Systems"):WaitForChild("Render")
const WorkerTemplate = RenderRoot:WaitForChild("Worker"):WaitForChild("ParallelWorker") :: LocalScript

const RenderConfig = require(ConfigsFolder:WaitForChild("RenderConfig"))
const EcsConfigs = require(ConfigsFolder:WaitForChild("EcsConfigs"))
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const RenderMath = require(RenderRoot:WaitForChild("Core"):WaitForChild("RenderMath"))
const WorkerPartitionHelper = require(script.Parent:WaitForChild("WorkerPartitionHelper"))

const ACTOR_COUNT = RenderConfig.ActorCount :: number
const TEXTURE_SIZE = RenderConfig.TextureSize :: number
const IMAGE_LABEL_NAME = RenderConfig.RendererImageLabelName :: string
const COMPONENT_STRIDE = EcsConfigs.PositionStride :: number
const DIRECTION_STRIDE = EcsConfigs.DirectionStride :: number
const VISUAL_STRIDE = EcsConfigs.VisualStride :: number
const PROPERTIES_STRIDE = EcsConfigs.SettingsStride :: number
const MAX_WORKER_SLOTS = RenderConfig.MaxWorkerSlots :: number
const STAGE_CHUNK_BUCKET_ENTITIES, PLAYER_GUI_TIMEOUT = 64 :: number, 10 :: number
const WORKER_FOLDER_NAME = "RenderWorkers" :: string

const StageChunkCounts = table.create(MAX_WORKER_SLOTS, 0) :: { number }
const CachedStageChunkCap = table.create(MAX_WORKER_SLOTS, 0) :: { number }
const CachedPosSlices, CachedSizeSlices, CachedDirSlices = {} :: { buffer }, {} :: { buffer }, {} :: { buffer }
const CachedVisSlices, CachedPropSlices = {} :: { buffer }, {} :: { buffer }

local RenderWorkerGateway = {}

function RenderWorkerGateway.CreateDisplayGui(
	TargetParent: Instance?, Width: number, Height: number, GuiName: string
): (ScreenGui?, ImageLabel?, EditableImage?)
	const LocalPlayer = Players.LocalPlayer :: Player
	const ResolvedParent: Instance? = TargetParent or (if LocalPlayer then LocalPlayer:WaitForChild("PlayerGui", PLAYER_GUI_TIMEOUT) else nil)
	if not ResolvedParent then
		warn("[Renderer] PlayerGui did not load within timeout; display GUI not created.")
		return nil, nil, nil
	end

	const Success: boolean, CreatedResult: any = pcall(function()
		return AssetService:CreateEditableImage({ Size = Vector2.new(Width, Height) })
	end)
	if not Success or not CreatedResult then
		warn("[Renderer] Failed to create EditableImage:", CreatedResult)
		return nil, nil, nil
	end
	const EditableImg = CreatedResult :: EditableImage

	const CreatedGui = Instance.new("ScreenGui")
	CreatedGui.Name = GuiName
	CreatedGui.IgnoreGuiInset, CreatedGui.ResetOnSpawn, CreatedGui.Enabled = true, false, true
	CreatedGui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling

	const CreatedLabel = Instance.new("ImageLabel")
	CreatedLabel.Name = IMAGE_LABEL_NAME
	CreatedLabel.AnchorPoint, CreatedLabel.Position, CreatedLabel.Size = Vector2.zero, UDim2.fromScale(0, 0), UDim2.fromScale(1, 1)
	CreatedLabel.BackgroundTransparency, CreatedLabel.BorderSizePixel = 1, 0
	CreatedLabel.ImageRectOffset, CreatedLabel.ImageRectSize = Vector2.zero, Vector2.new(Width, Height)
	CreatedLabel.ImageContent = Content.fromObject(EditableImg) :: Content
	CreatedLabel.Parent = CreatedGui
	CreatedGui.Parent = ResolvedParent
	return CreatedGui, CreatedLabel, EditableImg
end

function RenderWorkerGateway.InitializeWorkers(
	BindWorkers: boolean,
	OnStageReturned: (
		ChunkIdx: number, FrameId: number, UntexTris: buffer, UntexBounds: buffer, UntexCount: number,
		TexTris: buffer, TexBounds: buffer, TexCount: number, RowWorkDiff: buffer, StageElapsed: number
	) -> (),
	OnBandReturned: (
		FrameId: number, WorkerCpuTime: number, UploadCpuTime: number,
		BandStartY: number?, BandEndY: number?, WorkerIdx: number?,
		TileSecs: number?, SpriteSecs: number?, CacheHits: number?, CacheMisses: number?
	) -> (),
	GetActiveFrameAndImage: () -> (number, EditableImage?)
): ({ Actor }, Folder?, { RBXScriptConnection })
	if not BindWorkers then return {}, nil, {} end
	const LocalPlayer = Players.LocalPlayer :: Player
	if not LocalPlayer then return {}, nil, {} end

	const PlayerScripts = LocalPlayer:WaitForChild("PlayerScripts")
	const ExistingFolder = PlayerScripts:FindFirstChild(WORKER_FOLDER_NAME)
	if ExistingFolder then ExistingFolder:Destroy() end

	const WorkerFolder = Instance.new("Folder")
	WorkerFolder.Name = WORKER_FOLDER_NAME
	const StageReturnEvent = Instance.new("BindableEvent")
	StageReturnEvent.Name = "StageReturnEvent"; StageReturnEvent.Parent = WorkerFolder
	const BandReturnEvent = Instance.new("BindableEvent")
	BandReturnEvent.Name = "BandReturnEvent"; BandReturnEvent.Parent = WorkerFolder

	const Connections = {} :: { RBXScriptConnection }
	table.insert(Connections, StageReturnEvent.Event:Connect(OnStageReturned))
	table.insert(
		Connections,
		BandReturnEvent.Event:Connect(function(
			BandPixelSlice: buffer, FrameId: number, BandStartY: number, BandEndY: number,
			BandWidth: number, WorkerComputeSeconds: number?, WorkerUploadSeconds: number?, WorkerIdx: number?,
			TileSecs: number?, SpriteSecs: number?, CacheHits: number?, CacheMisses: number?
		)
			const ActiveFrameId: number, ActiveImg: EditableImage? = GetActiveFrameAndImage()
			if FrameId ~= ActiveFrameId then return end
			local UploadElapsed = (WorkerUploadSeconds or 0) :: number
			if ActiveImg and BandStartY <= BandEndY and buffer.len(BandPixelSlice) > 0 then
				const UploadStart = os.clock() :: number
				ActiveImg:WritePixelsBuffer(Vector2.new(0, BandStartY), Vector2.new(BandWidth, BandEndY - BandStartY + 1), BandPixelSlice)
				UploadElapsed += os.clock() - UploadStart
			end
			OnBandReturned(FrameId, (WorkerComputeSeconds or 0) :: number, UploadElapsed, BandStartY, BandEndY, WorkerIdx, TileSecs, SpriteSecs, CacheHits, CacheMisses)
		end)
	)

	const WorkerActors = {} :: { Actor }
	for i = 1, ACTOR_COUNT do
		const WorkerActor = Instance.new("Actor")
		WorkerActor.Name = "RenderWorker" .. tostring(i); WorkerActor.Parent = WorkerFolder
		const WorkerScript = WorkerTemplate:Clone()
		WorkerScript.Name = "ParallelWorker"; WorkerScript.Enabled = true; WorkerScript.Parent = WorkerActor
		table.insert(WorkerActors, WorkerActor)
	end

	WorkerFolder.Parent = PlayerScripts
	return WorkerActors, WorkerFolder, Connections
end

function RenderWorkerGateway.ShutdownWorkers(WorkerFolder: Folder?, Connections: { RBXScriptConnection })
	for _, Connection: RBXScriptConnection in ipairs(Connections) do Connection:Disconnect() end
	table.clear(Connections)
	if WorkerFolder then WorkerFolder:Destroy() end
end

function RenderWorkerGateway.BroadcastTargetImage(WorkerActors: { Actor }, TargetImage: EditableImage?)
	for _, TargetActor: Actor in ipairs(WorkerActors) do
		TargetActor:SendMessage("Set Target Image", TargetImage)
	end
end

function RenderWorkerGateway.BroadcastTextures(WorkerActors: { Actor }, LoadedTextureBuffers: { [number]: buffer })
	for _, TargetActor: Actor in ipairs(WorkerActors) do
		TargetActor:SendMessage("Set Texture Table", LoadedTextureBuffers, TEXTURE_SIZE, TEXTURE_SIZE)
	end
end

function RenderWorkerGateway.DispatchStageChunks(
	WorkerActors: { Actor }, Storage: EcsTypes.EcsStorageTable,
	EntityCount: number, Cam: RenderMath.CameraFrame, FrameId: number
): number
	const WorkerCount = #WorkerActors :: number
	if WorkerCount <= 0 or EntityCount <= 0 then return 0 end

	const PosBuf, SizeBuf, DirBuf = Storage.Position, Storage.Size, Storage.Direction
	const VisBuf, PropBuf = Storage.Visual, Storage.Settings
	const DispatchedChunks = WorkerPartitionHelper.ComputeStageChunkCounts(EntityCount, WorkerCount, StageChunkCounts) :: number
	local StartIdx = 0 :: number

	for i = 1, DispatchedChunks do
		const ChunkCount = StageChunkCounts[i] :: number
		const CompBytes, DirBytes = ChunkCount * COMPONENT_STRIDE, ChunkCount * DIRECTION_STRIDE
		const VisBytes, PropBytes = ChunkCount * VISUAL_STRIDE, ChunkCount * PROPERTIES_STRIDE
		const BucketCount = ((ChunkCount + STAGE_CHUNK_BUCKET_ENTITIES - 1) // STAGE_CHUNK_BUCKET_ENTITIES) * STAGE_CHUNK_BUCKET_ENTITIES :: number
		const PrevCap = CachedStageChunkCap[i] :: number
		if PrevCap < ChunkCount or PrevCap > BucketCount * 2 then
			CachedStageChunkCap[i] = BucketCount
			CachedPosSlices[i], CachedSizeSlices[i] = buffer.create(BucketCount * COMPONENT_STRIDE), buffer.create(BucketCount * COMPONENT_STRIDE)
			CachedDirSlices[i] = buffer.create(BucketCount * DIRECTION_STRIDE)
			CachedVisSlices[i], CachedPropSlices[i] = buffer.create(BucketCount * VISUAL_STRIDE), buffer.create(BucketCount * PROPERTIES_STRIDE)
		end
		const PosSlice, SizeSlice, DirSlice = CachedPosSlices[i], CachedSizeSlices[i], CachedDirSlices[i]
		const VisSlice, PropSlice = CachedVisSlices[i], CachedPropSlices[i]
		buffer.copy(PosSlice, 0, PosBuf, StartIdx * COMPONENT_STRIDE, CompBytes)
		buffer.copy(SizeSlice, 0, SizeBuf, StartIdx * COMPONENT_STRIDE, CompBytes)
		buffer.copy(DirSlice, 0, DirBuf, StartIdx * DIRECTION_STRIDE, DirBytes)
		buffer.copy(VisSlice, 0, VisBuf, StartIdx * VISUAL_STRIDE, VisBytes)
		buffer.copy(PropSlice, 0, PropBuf, StartIdx * PROPERTIES_STRIDE, PropBytes)
		WorkerActors[i]:SendMessage("Stage Entities", i, PosSlice, SizeSlice, DirSlice, VisSlice, PropSlice, ChunkCount, Cam, FrameId)
		StartIdx += ChunkCount
	end
	return DispatchedChunks
end

function RenderWorkerGateway.DispatchTileBands(
	WorkerActors: { Actor }, UntexSlices: { buffer }, UntexBytes: { number },
	TexSlices: { buffer }, TexBytes: { number }, BandStarts: { number }, BandEnds: { number },
	FrameId: number, ActiveWidth: number, ActiveHeight: number, SpriteSlice: buffer?, SpriteCount: number?
)
	for i, TargetActor: Actor in ipairs(WorkerActors) do
		TargetActor:SendMessage(
			"Execute Rendering", UntexSlices[i], UntexBytes[i], TexSlices[i], TexBytes[i],
			FrameId, BandStarts[i], BandEnds[i], ActiveWidth, ActiveHeight, i, SpriteSlice, SpriteCount
		)
	end
end

return RenderWorkerGateway
