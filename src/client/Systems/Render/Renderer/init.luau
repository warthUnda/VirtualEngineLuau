--!strict
--!optimize 2

--[=[
	@class Renderer
	Single-function `Renderer.DrawFrame` pipeline coordinating viewport/camera sync,
	pre-parallel `RasterInfoBuffer`-driven item organization (`OrganizeItems`),
	and direct parallel stage-to-rasterization dispatch.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const ConfigsFolder = SharedFolder:WaitForChild("Configs")
const SystemsFolder = SharedFolder:WaitForChild("Systems")
const SharedRenderRoot = SystemsFolder:WaitForChild("Render")
const ClientFolder = script.Parent.Parent.Parent
const RenderRoot = script.Parent
const RasterizerFolder = RenderRoot:WaitForChild("Rasterizer")

-- Libraries --
const RenderConfig = require(ConfigsFolder:WaitForChild("RenderConfig"))
const EcsConfigs = require(ConfigsFolder:WaitForChild("EcsConfigs"))
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const SettingsComponent = require(SystemsFolder:WaitForChild("Ecs"))
const Night = require(ClientFolder:WaitForChild("SubSystems"):WaitForChild("Night"))
const RenderingRep = require(SharedRenderRoot:WaitForChild("RenderingRep"))
const BufferHelper = require(RasterizerFolder:WaitForChild("BufferHelper"))
const RenderWorkerGateway = require(RasterizerFolder:WaitForChild("RenderWorkerGateway"))
const WorkerItemOrganizer = require(RasterizerFolder:WaitForChild("WorkerItemOrganizer"))
const WorkerPartitionHelper = require(RasterizerFolder:WaitForChild("WorkerPartitionHelper"))
const RenderMath = require(RenderRoot:WaitForChild("Geometry"):WaitForChild("RenderMath"))
const Culling = require(RenderRoot:WaitForChild("Culling"))
const Geometry = require(RenderRoot:WaitForChild("Geometry"))
const Shadows = require(RenderRoot:WaitForChild("Shadows"))
const Texture = require(RenderRoot:WaitForChild("Texture"))
const RasterInfoBuffer = require(RasterizerFolder:WaitForChild("RasterInfoBuffer"))
const RendererStateHelper = require(script:WaitForChild("RendererStateHelper"))

-- Configs --
const COMPONENT_STRIDE = EcsConfigs.PositionStride :: number
const DIRECTION_STRIDE = EcsConfigs.DirectionStride :: number
const VISUAL_STRIDE = EcsConfigs.VisualStride :: number
const PROPERTIES_STRIDE = EcsConfigs.SettingsStride :: number
const RENDER_MASK = SettingsComponent.RenderMask :: number
const IS_AABB_MASK = SettingsComponent.IsAabbMask :: number
const PREP_SYNC_BUCKET = 64 :: number
const FRAME_IN_FLIGHT_TIMEOUT = RenderConfig.FrameInFlightTimeout :: number

-- Variables --
local SyncRasterizer: any = nil
local PrepSyncCap = 0 :: number
local PrepDirCap = 0 :: number
local PrepPosBuf = buffer.create(0) :: buffer
local PrepSizeBuf = buffer.create(0) :: buffer
local PrepDirBuf = buffer.create(0) :: buffer
local PrepVisBuf = buffer.create(0) :: buffer
local PrepPropBuf = buffer.create(0) :: buffer
local PrepVerBuf = buffer.create(0) :: buffer

-- Buffers
const EmptyPrepBuf = buffer.create(0) :: buffer
const PrepFrameBuf = buffer.create(120 + RenderConfig.MaxWorkerSlots * 4) :: buffer

-- Tables --
local Renderer = {}

-- Local Functions --
local function SyncPrepScene(
	PrepActor: Actor,
	WorkerActors: { Actor },
	Storage: EcsTypes.EcsStorageTable,
	SceneCount: number,
	Rev: number?,
	Epoch: number
)
	if SceneCount <= 0 then
		PrepActor:SendMessage(
			"Sync Scene", EmptyPrepBuf, EmptyPrepBuf, EmptyPrepBuf, EmptyPrepBuf, EmptyPrepBuf, nil, 0, Rev, Epoch
		)
		for _, TargetActor: Actor in ipairs(WorkerActors) do
			TargetActor:SendMessage(
				"Sync Scene", EmptyPrepBuf, EmptyPrepBuf, EmptyPrepBuf, EmptyPrepBuf, EmptyPrepBuf, nil, 0, Rev, Epoch
			)
		end
		return
	end

	const Bucket = PREP_SYNC_BUCKET * ((SceneCount + PREP_SYNC_BUCKET - 1) // PREP_SYNC_BUCKET) :: number
	if PrepSyncCap < SceneCount or PrepSyncCap > Bucket + PREP_SYNC_BUCKET then
		PrepSyncCap = Bucket
		PrepPosBuf = buffer.create(Bucket * COMPONENT_STRIDE)
		PrepSizeBuf = buffer.create(Bucket * COMPONENT_STRIDE)
		PrepVisBuf = buffer.create(Bucket * VISUAL_STRIDE)
		PrepPropBuf = buffer.create(Bucket * PROPERTIES_STRIDE)
		PrepVerBuf = buffer.create(Bucket * 4)
	end
	const SrcSettings = Storage.Settings
	buffer.copy(PrepPosBuf, 0, Storage.Position, 0, SceneCount * COMPONENT_STRIDE)
	buffer.copy(PrepSizeBuf, 0, Storage.Size, 0, SceneCount * COMPONENT_STRIDE)
	buffer.copy(PrepVisBuf, 0, Storage.Visual, 0, SceneCount * VISUAL_STRIDE)
	buffer.copy(PrepPropBuf, 0, SrcSettings, 0, SceneCount * PROPERTIES_STRIDE)

	local MaxRotatedIdx = -1 :: number
	for Idx = 0, SceneCount - 1 do
		const PropReg = buffer.readu32(SrcSettings, Idx * PROPERTIES_STRIDE) :: number
		if bit32.band(PropReg, RENDER_MASK) == RENDER_MASK and not bit32.btest(PropReg, IS_AABB_MASK) then
			MaxRotatedIdx = Idx
		end
	end
	local DirArg = EmptyPrepBuf :: buffer
	if MaxRotatedIdx >= 0 then
		const NeededDirCount = MaxRotatedIdx + 1 :: number
		const DirBucket = PREP_SYNC_BUCKET * ((NeededDirCount + PREP_SYNC_BUCKET - 1) // PREP_SYNC_BUCKET) :: number
		if PrepDirCap < NeededDirCount or PrepDirCap > DirBucket + PREP_SYNC_BUCKET then
			PrepDirCap = DirBucket
			PrepDirBuf = buffer.create(DirBucket * DIRECTION_STRIDE)
		end
		buffer.copy(PrepDirBuf, 0, Storage.Direction, 0, NeededDirCount * DIRECTION_STRIDE)
		DirArg = PrepDirBuf
	end

	const SrcVer = Storage.VersionBuffer
	if SrcVer ~= nil then
		buffer.copy(PrepVerBuf, 0, SrcVer, 0, SceneCount * 4)
	end
	const VerArg = if SrcVer ~= nil then PrepVerBuf else nil
	PrepActor:SendMessage(
		"Sync Scene", PrepPosBuf, PrepSizeBuf, DirArg, PrepVisBuf, PrepPropBuf, VerArg, SceneCount, Rev, Epoch
	)
	for _, TargetActor: Actor in ipairs(WorkerActors) do
		TargetActor:SendMessage(
			"Sync Scene", PrepPosBuf, PrepSizeBuf, DirArg, PrepVisBuf, PrepPropBuf, VerArg, SceneCount, Rev, Epoch
		)
	end
end

-- Functions --
-- ============================================================================
-- 1. FRAME RENDERING PIPELINE
-- ============================================================================

--[=[
	Executes a single frame of the rendering pipeline.
	@param Self any -- Renderer instance state.
	@param StorageOverride EcsTypes.EcsStorageTable? -- Optional ECS storage override.
	@param EntityCountOverride number? -- Optional active entity count override.
	@param CameraCFrameOverride CFrame? -- Optional camera CFrame override.
	@param CameraFOVOverride number? -- Optional vertical FOV override in degrees.
	@return boolean -- True when a frame was dispatched or rasterized.
]=]
function Renderer.DrawFrame(
	Self: any,
	StorageOverride: EcsTypes.EcsStorageTable?,
	EntityCountOverride: number?,
	CameraCFrameOverride: CFrame?,
	CameraFOVOverride: number?
): boolean
	if not Self.Initialized then
		Self:Init(nil, true)
	end
	const Storage = StorageOverride or Self.Storage
	if not Storage then
		return false
	end
	const CameraCFrame = CameraCFrameOverride or Self.Camera.CameraCFrame
	const CameraFOV = CameraFOVOverride or Self.Camera.CameraFOV
	if not CameraCFrame or not CameraFOV then
		return false
	end

	const NowClock = os.clock() :: number
	local TimedOut = false :: boolean
	if Self.FrameInFlight then
		if (NowClock - Self.LastDispatchClock) < FRAME_IN_FLIGHT_TIMEOUT then
			return false
		end
		TimedOut = true
		Self.FrameInFlight = false
		Self.PrevDirtyMinY, Self.PrevDirtyMaxY = 0, Self.Height - 1
	end

	if not RendererStateHelper.ShouldRenderFrame(Self, NowClock) then
		return false
	end

	if CameraCFrameOverride == nil and CameraFOVOverride == nil then
		BufferHelper.SyncViewportAndScale(Self, workspace.CurrentCamera)
	end
	const Width: number, Height: number = Self.Width, Self.Height
	print("[Renderer] Frame Resolution:", Width, "x", Height)
	RenderMath.SyncCameraFrame(Self, CameraCFrame, CameraFOV, Width, Height)
	RenderingRep.ApplyWorkerEntitiesBudget(Self.CameraFrame)
	const ClockTime = Night.WriteLight(Self.CameraFrame) :: number

	const WorkerActors = Self.WorkerActors :: { Actor }
	const ExpectedWorkers = #WorkerActors :: number
	local WorkersReady = Self.WorkersReadyCache :: boolean
	if not WorkersReady and ExpectedWorkers > 0 then
		WorkersReady = RenderWorkerGateway.AreWorkersReady(WorkerActors)
		if WorkersReady then
			Self.WorkersReadyCache = true
		end
	end
	const PrepActor = Self.PrepActor :: Actor?
	if ExpectedWorkers > 0 and PrepActor ~= nil and not WorkersReady then
		return false
	end

	const FrameId = Self.CurrentFrame + 1 :: number
	Self.CurrentFrame, Self.ActiveFrameWidth, Self.ActiveFrameHeight = FrameId, Width, Height
	Self.Received, Self.ExpectedWorkers = 0, ExpectedWorkers
	Self.LastDispatchClock = NowClock
	Self.LastGatherCpuTime, Self.MaxStageCpuTime, Self.MaxWorkerCpuTime, Self.UploadCpuTime = 0, 0, 0, 0
	Self.LastStagedTriangleCount = 0

	const MaxSlots = buffer.len(Storage.Settings) // PROPERTIES_STRIDE :: number
	const SceneCount = if EntityCountOverride ~= nil then math.clamp(EntityCountOverride, 0, MaxSlots) else MaxSlots :: number

	if WorkersReady and PrepActor ~= nil then
		if Self.CullBvh ~= nil then
			Self.CullBvh = nil
		end
		Texture.SyncForFrame(Self)
		const SpriteSlice: buffer, SpriteCount: number = Self.QuadRenderer:StageSpritesToBuffer(Self, nil)
		const Rev = Storage.MutationRevision :: number?
		const StorageChanged = (Storage ~= Self.LastPrepStorage) :: boolean
		if StorageChanged then
			Self.PrepStorageEpoch += 1
		end
		if StorageChanged or SceneCount ~= Self.LastPrepCount or Rev == nil or Rev ~= Self.LastPrepRevision then
			SyncPrepScene(PrepActor, WorkerActors, Storage, SceneCount, Rev, Self.PrepStorageEpoch)
			Self.LastPrepStorage, Self.LastPrepCount, Self.LastPrepRevision = Storage, SceneCount, Rev or -1
		end
		RenderMath.PackCameraFrame(PrepFrameBuf, Self.CameraFrame, ClockTime, Self.WorkerBandWeights, ExpectedWorkers)
		PrepActor:SendMessage("Prep Frame", FrameId, PrepFrameBuf, SpriteSlice, SpriteCount, TimedOut)
		Self.FrameInFlight = true
		Self.LastGatherCpuTime = os.clock() - NowClock
		return true
	end

	const StageStorage, PackedCount, RawVisibleCount = Culling.Execute(Self, Storage, SceneCount)
	buffer.fill(Self.RowWorkDiff, 0, 0, (Height + 1) * 4)
	const SpriteSlice: buffer, SpriteCount: number = Self.QuadRenderer:StageSpritesToBuffer(Self, Self.RowWorkDiff)

	if PackedCount <= 0 and SpriteCount <= 0 then
		Self.LastGatherCpuTime = os.clock() - NowClock
		if Self.RasterInfo ~= nil then
			RasterInfoBuffer.Reset(Self.RasterInfo, Height)
		end
		if SyncRasterizer == nil then SyncRasterizer = require(RasterizerFolder) end
		SyncRasterizer.ClearEmpty(Self, Width, Height, WorkersReady)
		return true
	end

	if not WorkersReady then
		Self.LastGatherCpuTime = os.clock() - NowClock
		const UntexCount: number, TexCount: number =
			Geometry.Stage(Self, StageStorage, Storage, PackedCount, RawVisibleCount)
		if SyncRasterizer == nil then SyncRasterizer = require(RasterizerFolder) end
		SyncRasterizer.ExecuteSync(Self, UntexCount, TexCount, SpriteSlice, SpriteCount, Width, Height)
		return true
	end

	Texture.SyncForFrame(Self)
	if TimedOut or Self.RasterInfo.Height ~= Height then
		RasterInfoBuffer.Reset(Self.RasterInfo, Height)
	end
	WorkerItemOrganizer.PartitionBandsFromInfo(
		Self.RasterInfo, Self.CumulativeWork, Self.RowToWorker, Self.RowWorkDiff,
		Height, ExpectedWorkers, Self.BandStarts, Self.BandEnds, Self.WorkerBandWeights
	)

	local ShadowTris = 0 :: number
	if Self.CullBvh ~= nil and RawVisibleCount > 0 then
		Self.StageOutput.UntexCount, Self.StageOutput.TexCount = 0, 0
		Shadows.Stage(Self.CullBvh, Storage, RawVisibleCount, Self.CameraFrame, Self.StageScratch, Self.StageOutput)
		ShadowTris = Self.StageOutput.UntexCount :: number
		if ShadowTris > 0 then
			Self.ChunkUntexTris[1], Self.ChunkUntexBounds[1], Self.ChunkUntexCounts[1] =
				Self.StageOutput.UntexTris, Self.StageOutput.UntexBounds, ShadowTris
			Self.ChunkTexTris[1], Self.ChunkTexBounds[1], Self.ChunkTexCounts[1] =
				Self.StageOutput.TexTris, Self.StageOutput.TexBounds, 0
			const ScatterReq = Self.ScatterReq
			ScatterReq.ChunkCount, ScatterReq.ActiveHeight, ScatterReq.WorkerCount = 1, Height, ExpectedWorkers
			WorkerPartitionHelper.ScatterDualChunksToWorkers(ScatterReq)
		end
	end

	RenderWorkerGateway.OrganizeItems(
		ExpectedWorkers,
		StageStorage,
		PackedCount,
		if Self.UseIndexedStage then Self.SortedIds else nil,
		if Self.UseIndexedStage then Self.SubScratch else nil,
		Self.CameraFrame,
		Self.RowToWorker,
		Height
	)
	const GatherElapsed = os.clock() - NowClock :: number
	Self.LastGatherCpuTime = GatherElapsed
	Self.FrameInFlight = true
	RenderWorkerGateway.SendOrganizedBands(
		WorkerActors,
		Self.CameraFrame,
		if ShadowTris > 0 then Self.WorkerUntexSlices else nil,
		if ShadowTris > 0 then Self.WorkerUntexBytes else nil,
		Self.BandStarts,
		Self.BandEnds,
		Width,
		Height,
		SpriteSlice,
		SpriteCount,
		FrameId,
		GatherElapsed
	)
	return true
end

return Renderer
