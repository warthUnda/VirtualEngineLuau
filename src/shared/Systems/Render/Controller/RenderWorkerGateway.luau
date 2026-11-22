--!strict
--!native
--!optimize 2

--[=[
	@class RenderWorkerGateway
	Actor transport gateway for display GUI creation, worker Actor pool lifecycle,
	weighted Pass-1 stage chunk dispatch, and Pass-2 tile band dispatch/upload.
]=]

-- Services --
const Players = game:GetService("Players") :: Players
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage
const AssetService = game:GetService("AssetService") :: AssetService

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const RenderRoot = SharedFolder:WaitForChild("Systems"):WaitForChild("Render")
const WorkerTemplate = RenderRoot:WaitForChild("Worker"):WaitForChild("ParallelWorker") :: LocalScript

-- Libraries --
-- NOTE: these requires are written as one inline chain on purpose. The Luau language server
-- cannot follow requires that go through `const` aliases, so aliased versions show false
-- "Unknown require" errors in VS Code. At runtime this is identical to the aliased form.
const RenderConfig = require(
	game:GetService("ReplicatedStorage"):WaitForChild("Shared"):WaitForChild("Configs"):WaitForChild("RenderConfig")
)
const EcsConfigs = require(
	game:GetService("ReplicatedStorage"):WaitForChild("Shared"):WaitForChild("Configs"):WaitForChild("EcsConfigs")
)
const EcsTypes = require(
	game:GetService("ReplicatedStorage"):WaitForChild("Shared"):WaitForChild("Types"):WaitForChild("EcsTypes")
)
const RenderMath = require(
	game:GetService("ReplicatedStorage")
		:WaitForChild("Shared")
		:WaitForChild("Systems")
		:WaitForChild("Render")
		:WaitForChild("Core")
		:WaitForChild("RenderMath")
)
const WorkerPartitionHelper = require(script.Parent:WaitForChild("WorkerPartitionHelper"))

-- Configs --
const ACTOR_COUNT = RenderConfig.ActorCount :: number
const TEXTURE_SIZE = RenderConfig.TextureSize :: number
const IMAGE_LABEL_NAME = RenderConfig.RendererImageLabelName :: string
const COMPONENT_STRIDE = EcsConfigs.PositionStride :: number
const DIRECTION_STRIDE = EcsConfigs.DirectionStride :: number
const VISUAL_STRIDE = EcsConfigs.VisualStride :: number
const PROPERTIES_STRIDE = EcsConfigs.SettingsStride :: number
const MAX_WORKER_SLOTS = RenderConfig.MaxWorkerSlots :: number
const PLAYER_GUI_TIMEOUT = 10 :: number
const WORKER_FOLDER_NAME = "RenderWorkers" :: string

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
	@return (ScreenGui?, ImageLabel?, EditableImage?) -- Created display GUI instances (nil if creation failed).
]=]
function RenderWorkerGateway.CreateDisplayGui(
	TargetParent: Instance?,
	Width: number,
	Height: number,
	GuiName: string
): (ScreenGui?, ImageLabel?, EditableImage?)
	const LocalPlayer = Players.LocalPlayer :: Player
	const ResolvedParent: Instance? = TargetParent or LocalPlayer:WaitForChild("PlayerGui", PLAYER_GUI_TIMEOUT)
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
	CreatedLabel.ImageContent = Content.fromObject(EditableImg) :: Content
	CreatedLabel.Parent = CreatedGui

	CreatedGui.Parent = ResolvedParent
	return CreatedGui, CreatedLabel, EditableImg
end

--[=[
	Spawns parallel worker Actors under LocalPlayer.PlayerScripts and wires BindableEvent
	listeners for Pass-1 staged geometry and Pass-2 rendered bands.
	@param BindWorkers boolean -- When false, returns empty worker state without spawning Actors.
	@param OnStageReturned (number, number, buffer, buffer, number, buffer, buffer, number, buffer, number) -> () -- Pass-1 chunk callback.
	@param OnBandReturned (number, number, number, number?, number?) -> () -- Pass-2 band completion callback.
	@param GetActiveFrameAndImage () -> (number, EditableImage?) -- Accessor returning active frame ID and target EditableImage.
	@return ({ Actor }, Folder?, { RBXScriptConnection }) -- Worker Actors, container Folder, and active connections.
]=]
function RenderWorkerGateway.InitializeWorkers(
	BindWorkers: boolean,
	OnStageReturned: (
		ChunkIdx: number,
		FrameId: number,
		UntexTris: buffer,
		UntexBounds: buffer,
		UntexCount: number,
		TexTris: buffer,
		TexBounds: buffer,
		TexCount: number,
		RowWorkDiff: buffer,
		StageElapsed: number
	) -> (),
	OnBandReturned: (
		FrameId: number,
		WorkerCpuTime: number,
		UploadCpuTime: number,
		BandStartY: number?,
		BandEndY: number?
	) -> (),
	GetActiveFrameAndImage: () -> (number, EditableImage?)
): ({ Actor }, Folder?, { RBXScriptConnection })
	if not BindWorkers then
		return {}, nil, {}
	end

	const LocalPlayer = Players.LocalPlayer :: Player
	const PlayerScripts = LocalPlayer:WaitForChild("PlayerScripts")
	const ExistingFolder = PlayerScripts:FindFirstChild(WORKER_FOLDER_NAME)
	if ExistingFolder then
		ExistingFolder:Destroy()
	end

	const WorkerFolder = Instance.new("Folder")
	WorkerFolder.Name = WORKER_FOLDER_NAME

	const StageReturnEvent = Instance.new("BindableEvent")
	StageReturnEvent.Name = "StageReturnEvent"
	StageReturnEvent.Parent = WorkerFolder

	const BandReturnEvent = Instance.new("BindableEvent")
	BandReturnEvent.Name = "BandReturnEvent"
	BandReturnEvent.Parent = WorkerFolder

	const Connections = {} :: { RBXScriptConnection }
	table.insert(Connections, StageReturnEvent.Event:Connect(OnStageReturned))
	table.insert(
		Connections,
		BandReturnEvent.Event:Connect(
			function(
				BandPixelSlice: buffer,
				FrameId: number,
				BandStartY: number,
				BandEndY: number,
				BandWidth: number,
				WorkerComputeSeconds: number?,
				WorkerUploadSeconds: number?
			)
				const ActiveFrameId: number, ActiveImg: EditableImage? = GetActiveFrameAndImage()
				if FrameId ~= ActiveFrameId then
					return
				end

				local UploadElapsed = (WorkerUploadSeconds or 0) :: number
				if ActiveImg and BandStartY <= BandEndY and buffer.len(BandPixelSlice) > 0 then
					const UploadStart = os.clock() :: number
					const BandHeight = BandEndY - BandStartY + 1 :: number
					ActiveImg:WritePixelsBuffer(
						Vector2.new(0, BandStartY),
						Vector2.new(BandWidth, BandHeight),
						BandPixelSlice
					)
					UploadElapsed += os.clock() - UploadStart
				end
				OnBandReturned(FrameId, (WorkerComputeSeconds or 0) :: number, UploadElapsed, BandStartY, BandEndY)
			end
		)
	)

	const WorkerActors = {} :: { Actor }
	for i = 1, ACTOR_COUNT do
		const WorkerActor = Instance.new("Actor")
		WorkerActor.Name = "RenderWorker" .. tostring(i)
		WorkerActor.Parent = WorkerFolder

		const WorkerScript = WorkerTemplate:Clone()
		WorkerScript.Name = "ParallelWorker"
		WorkerScript.Enabled = true
		WorkerScript.Parent = WorkerActor

		table.insert(WorkerActors, WorkerActor)
	end

	WorkerFolder.Parent = PlayerScripts
	return WorkerActors, WorkerFolder, Connections
end

--[=[
	Disconnects worker return listeners and destroys the spawned worker Actor container.
	@param WorkerFolder Folder? -- Spawned worker container folder.
	@param Connections { RBXScriptConnection } -- Active BindableEvent connections to disconnect.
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
	Broadcasts the target EditableImage reference to all parallel worker Actors for direct band upload.
	@param WorkerActors { Actor } -- Target parallel worker Actor list.
	@param TargetImage EditableImage? -- Target EditableImage instance (passed by reference with zero pixel copy).
]=]
function RenderWorkerGateway.BroadcastTargetImage(WorkerActors: { Actor }, TargetImage: EditableImage?)
	for _, TargetActor: Actor in ipairs(WorkerActors) do
		TargetActor:SendMessage("Set Target Image", TargetImage)
	end
end

--[=[
	Broadcasts decoded texture buffers to all parallel worker Actors.
	@param WorkerActors { Actor } -- Target parallel worker Actor list.
	@param LoadedTextureBuffers { [number]: buffer } -- Map of TextureId to RGBA texel buffers.
]=]
function RenderWorkerGateway.BroadcastTextures(WorkerActors: { Actor }, LoadedTextureBuffers: { [number]: buffer })
	for _, TargetActor: Actor in ipairs(WorkerActors) do
		TargetActor:SendMessage("Set Texture Table", LoadedTextureBuffers, TEXTURE_SIZE, TEXTURE_SIZE)
	end
end

--[=[
	Dispatches contiguous ECS entity chunks across parallel workers for Pass 1.
	@param WorkerActors { Actor } -- Target parallel worker Actor list.
	@param Storage EcsTypes.EcsStorageTable -- Source ECS storage.
	@param EntityCount number -- Total active entity slots to slice across workers.
	@param Cam RenderMath.CameraFrame -- Active camera basis and projection frustum data.
	@param FrameId number -- Monotonic frame identifier.
	@return number -- Number of stage chunks dispatched.
]=]
function RenderWorkerGateway.DispatchStageChunks(
	WorkerActors: { Actor },
	Storage: EcsTypes.EcsStorageTable,
	EntityCount: number,
	Cam: RenderMath.CameraFrame,
	FrameId: number
): number
	const WorkerCount = #WorkerActors
	if WorkerCount <= 0 or EntityCount <= 0 then
		return 0
	end

	const PosBuf = Storage.Position :: buffer
	const SizeBuf = Storage.Size :: buffer
	const DirBuf = Storage.Direction :: buffer
	const VisBuf = Storage.Visual :: buffer
	const PropBuf = Storage.Settings :: buffer

	const DispatchedChunks =
		WorkerPartitionHelper.ComputeStageChunkCounts(EntityCount, WorkerCount, StageChunkCounts) :: number
	local StartIdx = 0 :: number

	for i = 1, DispatchedChunks do
		const ChunkCount = StageChunkCounts[i] :: number
		const CompBytes = ChunkCount * COMPONENT_STRIDE :: number
		const DirBytes = ChunkCount * DIRECTION_STRIDE :: number
		const VisBytes = ChunkCount * VISUAL_STRIDE :: number
		const PropBytes = ChunkCount * PROPERTIES_STRIDE :: number

		-- Slice buffers are reused with slack so a changing visible-entity count (BVH culling)
		-- does not reallocate 5 buffers per chunk every frame.
		const Cap = CachedStageChunkCap[i] :: number
		if Cap < ChunkCount or ChunkCount < Cap * 0.5 then
			const NewCap = math.ceil(ChunkCount * 1.25) :: number
			CachedStageChunkCap[i] = NewCap
			CachedPosSlices[i] = buffer.create(NewCap * COMPONENT_STRIDE)
			CachedSizeSlices[i] = buffer.create(NewCap * COMPONENT_STRIDE)
			CachedDirSlices[i] = buffer.create(NewCap * DIRECTION_STRIDE)
			CachedVisSlices[i] = buffer.create(NewCap * VISUAL_STRIDE)
			CachedPropSlices[i] = buffer.create(NewCap * PROPERTIES_STRIDE)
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
			PosSlice,
			SizeSlice,
			DirSlice,
			VisSlice,
			PropSlice,
			ChunkCount,
			Cam,
			FrameId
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
			ActiveHeight
		)
	end
end

return RenderWorkerGateway