--!strict
--!native
--!optimize 2

-- Services --
const Players = game:GetService("Players") :: Players
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage
const AssetService = game:GetService("AssetService") :: AssetService

-- Imports --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const ConfigsFolder = SharedFolder:WaitForChild("Configs")
const RenderRoot = SharedFolder:WaitForChild("Systems"):WaitForChild("Render")
const WorkerTemplate = RenderRoot:WaitForChild("Worker"):WaitForChild("ParallelWorker") :: LocalScript

const RenderConfig = require(ConfigsFolder:WaitForChild("RenderConfig"))
const EcsConfigs = require(ConfigsFolder:WaitForChild("EcsConfigs"))
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const RenderMath = require(RenderRoot:WaitForChild("Geometry"):WaitForChild("RenderMath"))
const QuadRendererHelper = require(RenderRoot:WaitForChild("QuadRenderer"):WaitForChild("QuadRendererHelper"))
const WorkerPartitionHelper = require(script.Parent:WaitForChild("WorkerPartitionHelper"))

-- Settings --
const ACTOR_COUNT = RenderConfig.ActorCount :: number
const TEXTURE_SIZE = RenderConfig.TextureSize :: number
const IMAGE_LABEL_NAME = RenderConfig.RendererImageLabelName :: string
const COMPONENT_STRIDE = EcsConfigs.PositionStride :: number
const DIRECTION_STRIDE = EcsConfigs.DirectionStride :: number
const VISUAL_STRIDE = EcsConfigs.VisualStride :: number
const PROPERTIES_STRIDE = EcsConfigs.SettingsStride :: number
const MAX_WORKER_SLOTS = RenderConfig.MaxWorkerSlots :: number
const STAGE_CHUNK_BUCKET_ENTITIES = 32 :: number
const PLAYER_GUI_TIMEOUT = 10 :: number
const WORKER_FOLDER_NAME = "RenderWorkers" :: string
const VIRTUAL_SUB_BIT = 0x80000000 :: number
const SUB_INDEX_MASK = 0x7FFFFFFF :: number

-- Variables --
const EmptySpriteSlice = buffer.create(0) :: buffer
const StageChunkCounts = table.create(MAX_WORKER_SLOTS, 0) :: { number }
const CachedStageChunkCap = table.create(MAX_WORKER_SLOTS, 0) :: { number }
const CachedPosSlices, CachedSizeSlices, CachedDirSlices = {} :: { buffer }, {} :: { buffer }, {} :: { buffer }
const CachedVisSlices, CachedPropSlices = {} :: { buffer }, {} :: { buffer }

local RenderWorkerGateway = {}

-- Functions --

local function ensureStageChunkBuffers(SlotIdx: number, ChunkCount: number)
	const BucketCount = STAGE_CHUNK_BUCKET_ENTITIES
		* ((ChunkCount + STAGE_CHUNK_BUCKET_ENTITIES - 1) // STAGE_CHUNK_BUCKET_ENTITIES) :: number
	const PrevCap = CachedStageChunkCap[SlotIdx] :: number
	if PrevCap < ChunkCount or PrevCap > BucketCount + STAGE_CHUNK_BUCKET_ENTITIES then
		CachedStageChunkCap[SlotIdx] = BucketCount
		CachedPosSlices[SlotIdx] = buffer.create(BucketCount * COMPONENT_STRIDE)
		CachedSizeSlices[SlotIdx] = buffer.create(BucketCount * COMPONENT_STRIDE)
		CachedDirSlices[SlotIdx] = buffer.create(BucketCount * DIRECTION_STRIDE)
		CachedVisSlices[SlotIdx] = buffer.create(BucketCount * VISUAL_STRIDE)
		CachedPropSlices[SlotIdx] = buffer.create(BucketCount * PROPERTIES_STRIDE)
	end
end

--[=[
	Creates the display `ScreenGui`, `ImageLabel`, and `EditableImage` framebuffer.
]=]
function RenderWorkerGateway.CreateDisplayGui(
	TargetParent: Instance?, Width: number, Height: number, GuiName: string
): (ScreenGui?, ImageLabel?, EditableImage?)
	const LocalPlayer = Players.LocalPlayer :: Player
	const ResolvedParent: Instance? = TargetParent
		or (if LocalPlayer then LocalPlayer:WaitForChild("PlayerGui", PLAYER_GUI_TIMEOUT) else nil)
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
	CreatedGui.Name, CreatedGui.IgnoreGuiInset, CreatedGui.ResetOnSpawn, CreatedGui.Enabled = GuiName, true, false, true
	CreatedGui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling

	const CreatedLabel = Instance.new("ImageLabel")
	CreatedLabel.Name = IMAGE_LABEL_NAME
	CreatedLabel.AnchorPoint, CreatedLabel.Position, CreatedLabel.Size =
		Vector2.zero, UDim2.fromScale(0, 0), UDim2.fromScale(1, 1)
	CreatedLabel.BackgroundTransparency, CreatedLabel.BorderSizePixel = 1, 0
	CreatedLabel.ImageRectOffset, CreatedLabel.ImageRectSize = Vector2.zero, Vector2.new(Width, Height)
	CreatedLabel.ImageContent = Content.fromObject(EditableImg) :: Content
	CreatedLabel.Parent, CreatedGui.Parent = CreatedGui, ResolvedParent
	return CreatedGui, CreatedLabel, EditableImg
end

--[=[
	Spawns parallel `Actor` workers and wires stage/band return `BindableEvent` listeners.
]=]
function RenderWorkerGateway.InitializeWorkers(
	BindWorkers: boolean, OnStageReturned: (...any) -> (),
	OnBandReturned: (FrameId: number, WorkerCpuTime: number, UploadCpuTime: number, WorkerIdx: number) -> (),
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
	StageReturnEvent.Name, StageReturnEvent.Parent = "StageReturnEvent", WorkerFolder
	const BandReturnEvent = Instance.new("BindableEvent")
	BandReturnEvent.Name, BandReturnEvent.Parent = "BandReturnEvent", WorkerFolder

	const Connections = {
		StageReturnEvent.Event:Connect(OnStageReturned),
		BandReturnEvent.Event:Connect(function(
			BandPixelSlice: buffer, FrameId: number, BandStartY: number, BandEndY: number,
			BandWidth: number, WorkerComputeSeconds: number, WorkerUploadSeconds: number, WorkerIdx: number
		)
			const ActiveFrameId: number, ActiveImg: EditableImage? = GetActiveFrameAndImage()
			if FrameId ~= ActiveFrameId then return end
			local UploadElapsed = WorkerUploadSeconds :: number
			if ActiveImg and BandStartY <= BandEndY and buffer.len(BandPixelSlice) > 0 then
				const UploadStart = os.clock() :: number
				ActiveImg:WritePixelsBuffer(
					Vector2.new(0, BandStartY), Vector2.new(BandWidth, BandEndY - BandStartY + 1), BandPixelSlice
				)
				UploadElapsed += os.clock() - UploadStart
			end
			OnBandReturned(FrameId, WorkerComputeSeconds, UploadElapsed, WorkerIdx)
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
		const WorkerScript = WorkerTemplate:Clone()
		WorkerScript.Name, WorkerScript.Enabled, WorkerScript.Parent = "ParallelWorker", true, WorkerActor
		table.insert(WorkerActors, WorkerActor)
	end
	WorkerFolder.Parent = PlayerScripts
	return WorkerActors, WorkerFolder, Connections
end

--[=[
	Disconnects worker events and destroys `WorkerFolder`.
]=]
function RenderWorkerGateway.ShutdownWorkers(WorkerFolder: Folder?, Connections: { RBXScriptConnection })
	for _, Connection: RBXScriptConnection in ipairs(Connections) do Connection:Disconnect() end
	table.clear(Connections)
	if WorkerFolder then WorkerFolder:Destroy() end
end

--[=[
	Returns whether every `Actor` in `WorkerActors` (and `RenderPrepWorker` when present) has `WorkerReady == true`.
]=]
function RenderWorkerGateway.AreWorkersReady(WorkerActors: { Actor }): boolean
	const Count = #WorkerActors :: number
	if Count <= 0 then return false end
	for i = 1, Count do
		if WorkerActors[i]:GetAttribute("WorkerReady") ~= true then return false end
	end
	const Folder = WorkerActors[1].Parent
	const PrepActor = if Folder then Folder:FindFirstChild("RenderPrepWorker") else nil
	if PrepActor ~= nil and PrepActor:GetAttribute("WorkerReady") ~= true then return false end
	return true
end

--[=[
	Broadcasts `TargetImage` to all `WorkerActors`.
]=]
function RenderWorkerGateway.BroadcastTargetImage(WorkerActors: { Actor }, TargetImage: EditableImage?)
	for _, TargetActor: Actor in ipairs(WorkerActors) do TargetActor:SendMessage("Set Target Image", TargetImage) end
end

--[=[
	Broadcasts `LoadedTextureBuffers` to all `WorkerActors`.
]=]
function RenderWorkerGateway.BroadcastTextures(WorkerActors: { Actor }, LoadedTextureBuffers: { [number]: buffer })
	for _, TargetActor: Actor in ipairs(WorkerActors) do
		TargetActor:SendMessage("Set Texture Table", LoadedTextureBuffers, TEXTURE_SIZE, TEXTURE_SIZE)
	end
end

--[=[
	Packs front-to-back entity chunks from `Storage` into cached per-worker slice buffers (parallel-safe).
	Interleaves `SortedIds` round-robin across workers so near/mid/far clipping load is balanced.
]=]
function RenderWorkerGateway.PackStageChunks(
	WorkerCount: number, Storage: EcsTypes.EcsStorageTable, EntityCount: number,
	SortedIds: buffer?, SubScratch: any?, WorkerWeights: { number }?
): number
	if WorkerCount <= 0 or EntityCount <= 0 then return 0 end
	const PosBuf, SizeBuf, DirBuf = Storage.Position, Storage.Size, Storage.Direction
	const VisBuf, PropBuf = Storage.Visual, Storage.Settings

	if SortedIds ~= nil and SubScratch ~= nil then
		const Dispatched = math.min(WorkerCount, EntityCount) :: number
		const BaseCount = EntityCount // Dispatched :: number
		const Rem = EntityCount - BaseCount * Dispatched :: number
		const SubPos, SubSize, SubParents = SubScratch.SubPositions, SubScratch.SubSizes, SubScratch.SubParentIdxs
		for i = 1, Dispatched do
			const ChunkCount = BaseCount + (if i <= Rem then 1 else 0) :: number
			StageChunkCounts[i] = ChunkCount
			ensureStageChunkBuffers(i, ChunkCount)
			const PosSlice, SizeSlice, DirSlice = CachedPosSlices[i], CachedSizeSlices[i], CachedDirSlices[i]
			const VisSlice, PropSlice = CachedVisSlices[i], CachedPropSlices[i]
			local SrcIdx = i - 1 :: number
			for LocalSlot = 0, ChunkCount - 1 do
				const Key = buffer.readu32(SortedIds, SrcIdx * 4) :: number
				const DstComp, DstDir, Dst4 = LocalSlot * COMPONENT_STRIDE, LocalSlot * DIRECTION_STRIDE, LocalSlot * 4
				local SrcPosBuf, SrcSizeBuf = PosBuf, SizeBuf
				local SrcComp, MetaIdx = Key * COMPONENT_STRIDE, Key
				if bit32.btest(Key, VIRTUAL_SUB_BIT) then
					const SubIdx = bit32.band(Key, SUB_INDEX_MASK) - 1 :: number
					SrcPosBuf, SrcSizeBuf = SubPos, SubSize
					SrcComp, MetaIdx = SubIdx * COMPONENT_STRIDE, buffer.readu32(SubParents, SubIdx * 4)
				end
				const Meta4 = MetaIdx * 4 :: number
				buffer.writeu32(PosSlice, DstComp, buffer.readu32(SrcPosBuf, SrcComp))
				buffer.writeu32(PosSlice, DstComp + 4, buffer.readu32(SrcPosBuf, SrcComp + 4))
				buffer.writeu32(PosSlice, DstComp + 8, buffer.readu32(SrcPosBuf, SrcComp + 8))
				buffer.writeu32(SizeSlice, DstComp, buffer.readu32(SrcSizeBuf, SrcComp))
				buffer.writeu32(SizeSlice, DstComp + 4, buffer.readu32(SrcSizeBuf, SrcComp + 4))
				buffer.writeu32(SizeSlice, DstComp + 8, buffer.readu32(SrcSizeBuf, SrcComp + 8))
				buffer.copy(DirSlice, DstDir, DirBuf, MetaIdx * DIRECTION_STRIDE, DIRECTION_STRIDE)
				buffer.writeu32(VisSlice, Dst4, buffer.readu32(VisBuf, Meta4))
				buffer.writeu32(PropSlice, Dst4, buffer.readu32(PropBuf, Meta4))
				SrcIdx += Dispatched
			end
		end
		return Dispatched
	end

	const DispatchedChunks =
		WorkerPartitionHelper.ComputeStageChunkCounts(EntityCount, WorkerCount, StageChunkCounts, WorkerWeights) :: number
	local StartIdx = 0 :: number
	for i = 1, DispatchedChunks do
		const ChunkCount = StageChunkCounts[i] :: number
		ensureStageChunkBuffers(i, ChunkCount)
		buffer.copy(CachedPosSlices[i], 0, PosBuf, StartIdx * COMPONENT_STRIDE, ChunkCount * COMPONENT_STRIDE)
		buffer.copy(CachedSizeSlices[i], 0, SizeBuf, StartIdx * COMPONENT_STRIDE, ChunkCount * COMPONENT_STRIDE)
		buffer.copy(CachedDirSlices[i], 0, DirBuf, StartIdx * DIRECTION_STRIDE, ChunkCount * DIRECTION_STRIDE)
		buffer.copy(CachedVisSlices[i], 0, VisBuf, StartIdx * VISUAL_STRIDE, ChunkCount * VISUAL_STRIDE)
		buffer.copy(CachedPropSlices[i], 0, PropBuf, StartIdx * PROPERTIES_STRIDE, ChunkCount * PROPERTIES_STRIDE)
		StartIdx += ChunkCount
	end
	return DispatchedChunks
end

--[=[
	Dispatches pre-packed stage chunks to `WorkerActors` (must run synchronized).
]=]
function RenderWorkerGateway.SendPackedStageChunks(
	WorkerActors: { Actor }, DispatchedChunks: number, CamOrBuf: any, FrameId: number
)
	for i = 1, DispatchedChunks do
		WorkerActors[i]:SendMessage(
			"Stage Entities", i, CachedPosSlices[i], CachedSizeSlices[i], CachedDirSlices[i],
			CachedVisSlices[i], CachedPropSlices[i], StageChunkCounts[i], CamOrBuf, FrameId
		)
	end
end

--[=[
	Dispatches pre-packed stage chunks with historical Y-band metadata for direct worker-to-worker scatter + raster.
]=]
function RenderWorkerGateway.SendMeshStageChunks(
	WorkerActors: { Actor }, DispatchedChunks: number, CamBuf: buffer, BandMetaBuf: buffer,
	ShadowSlices: { buffer }?, ShadowBytes: { number }?, BandStarts: { number }, BandEnds: { number },
	SpriteSlice: buffer, SpriteCount: number, FrameId: number
)
	const HasSprites = (SpriteCount > 0) :: boolean
	for i = 1, DispatchedChunks do
		const SendSprites = (
			HasSprites and QuadRendererHelper.HasBandOverlap(SpriteSlice, SpriteCount, BandStarts[i], BandEnds[i])
		) :: boolean
		const ShadowBuf = if ShadowSlices ~= nil then ShadowSlices[i] else EmptySpriteSlice
		const ShadowByteCount = if ShadowBytes ~= nil then ShadowBytes[i] else 0
		WorkerActors[i]:SendMessage(
			"Stage Entities", i, CachedPosSlices[i], CachedSizeSlices[i], CachedDirSlices[i],
			CachedVisSlices[i], CachedPropSlices[i], StageChunkCounts[i], CamBuf, FrameId,
			BandMetaBuf, DispatchedChunks, ShadowBuf, ShadowByteCount,
			if SendSprites then SpriteSlice else EmptySpriteSlice, if SendSprites then SpriteCount else 0
		)
	end
end

--[=[
	Partitions and dispatches front-to-back entity chunks directly from `Storage` to `WorkerActors`.
]=]
function RenderWorkerGateway.DispatchStageChunks(
	WorkerActors: { Actor }, Storage: EcsTypes.EcsStorageTable, EntityCount: number,
	Cam: RenderMath.CameraFrame, FrameId: number, SortedIds: buffer?, SubScratch: any?, WorkerWeights: { number }?
): number
	const Dispatched = RenderWorkerGateway.PackStageChunks(
		#WorkerActors, Storage, EntityCount, SortedIds, SubScratch, WorkerWeights
	) :: number
	RenderWorkerGateway.SendPackedStageChunks(WorkerActors, Dispatched, Cam, FrameId)
	return Dispatched
end

--[=[
	Dispatches per-worker triangle slices and Y-band sprite slices for tile rasterization.
]=]
function RenderWorkerGateway.DispatchTileBands(
	WorkerActors: { Actor },
	UntexSlices: { buffer }, UntexBytes: { number }, TexSlices: { buffer }, TexBytes: { number },
	BandStarts: { number }, BandEnds: { number }, FrameId: number, ActiveWidth: number, ActiveHeight: number,
	SpriteSlice: buffer?, SpriteCount: number?
)
	const Count = (SpriteCount or 0) :: number
	const HasSprites = (Count > 0 and SpriteSlice ~= nil) :: boolean
	for i, TargetActor: Actor in ipairs(WorkerActors) do
		const StartY, EndY = BandStarts[i], BandEnds[i]
		const SendSprites = (
			HasSprites and QuadRendererHelper.HasBandOverlap(SpriteSlice :: buffer, Count, StartY, EndY)
		) :: boolean
		TargetActor:SendMessage(
			"Execute Rendering", UntexSlices[i], UntexBytes[i], TexSlices[i], TexBytes[i],
			FrameId, StartY, EndY, ActiveWidth, ActiveHeight, i,
			if SendSprites then SpriteSlice else EmptySpriteSlice, if SendSprites then Count else 0
		)
	end
end

return RenderWorkerGateway
