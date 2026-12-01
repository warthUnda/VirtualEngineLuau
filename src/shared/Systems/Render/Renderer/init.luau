--!strict
--!native
--!optimize 2

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Imports --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const ConfigsFolder = SharedFolder:WaitForChild("Configs")
const SystemsFolder = SharedFolder:WaitForChild("Systems")
const RenderRoot = SystemsFolder:WaitForChild("Render")

const RenderConfig = require(ConfigsFolder:WaitForChild("RenderConfig"))
const EcsConfigs = require(ConfigsFolder:WaitForChild("EcsConfigs"))
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const Night = require(SharedFolder:WaitForChild("SubSystems"):WaitForChild("Night"))
const RenderingRep = require(RenderRoot:WaitForChild("RenderingRep"))
const BufferHelper = require(RenderRoot:WaitForChild("Rasterizer"):WaitForChild("BufferHelper"))
const RenderMath = require(RenderRoot:WaitForChild("Geometry"):WaitForChild("RenderMath"))
const Culling = require(RenderRoot:WaitForChild("Culling"))
const Geometry = require(RenderRoot:WaitForChild("Geometry"))
const Shadows = require(RenderRoot:WaitForChild("Shadows"))
const Texture = require(RenderRoot:WaitForChild("Texture"))
const Rasterizer = require(RenderRoot:WaitForChild("Rasterizer"))

-- Settings --
const COMPONENT_STRIDE = EcsConfigs.PositionStride :: number
const DIRECTION_STRIDE = EcsConfigs.DirectionStride :: number
const VISUAL_STRIDE = EcsConfigs.VisualStride :: number
const PROPERTIES_STRIDE = EcsConfigs.SettingsStride :: number
const PREP_SYNC_BUCKET = 64 :: number
const FRAME_IN_FLIGHT_TIMEOUT = RenderConfig.FrameInFlightTimeout :: number
const PARALLEL_STAGE_THRESHOLD = RenderConfig.ParallelStageEntityThreshold :: number

-- Variables --
local PrepSyncCap = 0 :: number
local PrepPosBuf = buffer.create(0) :: buffer
local PrepSizeBuf = buffer.create(0) :: buffer
local PrepDirBuf = buffer.create(0) :: buffer
local PrepVisBuf = buffer.create(0) :: buffer
local PrepPropBuf = buffer.create(0) :: buffer
local PrepVerBuf = buffer.create(0) :: buffer
const PrepFrameBuf = buffer.create(108 + RenderConfig.MaxWorkerSlots * 4) :: buffer

local Renderer = {}

-- Functions --

local function syncPrepScene(
	PrepActor: Actor, Storage: EcsTypes.EcsStorageTable, SceneCount: number, Rev: number?, Epoch: number
)
	if SceneCount > 0 then
		const Bucket = PREP_SYNC_BUCKET * ((SceneCount + PREP_SYNC_BUCKET - 1) // PREP_SYNC_BUCKET) :: number
		if PrepSyncCap < SceneCount or PrepSyncCap > Bucket + PREP_SYNC_BUCKET then
			PrepSyncCap = Bucket
			PrepPosBuf = buffer.create(Bucket * COMPONENT_STRIDE)
			PrepSizeBuf = buffer.create(Bucket * COMPONENT_STRIDE)
			PrepDirBuf = buffer.create(Bucket * DIRECTION_STRIDE)
			PrepVisBuf = buffer.create(Bucket * VISUAL_STRIDE)
			PrepPropBuf = buffer.create(Bucket * PROPERTIES_STRIDE)
			PrepVerBuf = buffer.create(Bucket * 4)
		end
		buffer.copy(PrepPosBuf, 0, Storage.Position, 0, SceneCount * COMPONENT_STRIDE)
		buffer.copy(PrepSizeBuf, 0, Storage.Size, 0, SceneCount * COMPONENT_STRIDE)
		buffer.copy(PrepDirBuf, 0, Storage.Direction, 0, SceneCount * DIRECTION_STRIDE)
		buffer.copy(PrepVisBuf, 0, Storage.Visual, 0, SceneCount * VISUAL_STRIDE)
		buffer.copy(PrepPropBuf, 0, Storage.Settings, 0, SceneCount * PROPERTIES_STRIDE)
		const SrcVer = Storage.VersionBuffer
		if SrcVer ~= nil then
			buffer.copy(PrepVerBuf, 0, SrcVer, 0, SceneCount * 4)
		end
		PrepActor:SendMessage(
			"Sync Scene", PrepPosBuf, PrepSizeBuf, PrepDirBuf, PrepVisBuf, PrepPropBuf,
			if SrcVer ~= nil then PrepVerBuf else nil, SceneCount, Rev, Epoch
		)
		return
	end
	PrepActor:SendMessage(
		"Sync Scene", PrepPosBuf, PrepSizeBuf, PrepDirBuf, PrepVisBuf, PrepPropBuf, nil, 0, Rev, Epoch
	)
end

--[=[
	Executes a single frame of the rendering pipeline.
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

	if CameraCFrameOverride == nil and CameraFOVOverride == nil then
		BufferHelper.SyncViewportAndScale(Self, workspace.CurrentCamera)
	end
	const Width: number, Height: number = Self.Width, Self.Height
	RenderMath.SyncCameraFrame(Self, CameraCFrame, CameraFOV, Width, Height)
	const ClockTime = Night.WriteLight(Self.CameraFrame) :: number

	const WorkerActors = Self.WorkerActors :: { Actor }
	const ExpectedWorkers = #WorkerActors :: number
	const FrameId = Self.CurrentFrame + 1 :: number
	Self.CurrentFrame, Self.ActiveFrameWidth, Self.ActiveFrameHeight = FrameId, Width, Height
	Self.Received, Self.StagedReceived, Self.ExpectedWorkers = 0, 0, ExpectedWorkers
	Self.LastDispatchClock = NowClock
	Self.LastGatherCpuTime, Self.MaxStageCpuTime, Self.MaxWorkerCpuTime, Self.UploadCpuTime = 0, 0, 0, 0
	Self.LastStagedTriangleCount = 0
	Self.PreStagedShadowDone, Self.PreStagedShadowCount = false, 0

	const MaxSlots = buffer.len(Storage.Settings) // PROPERTIES_STRIDE :: number
	const SceneCount = if EntityCountOverride ~= nil then math.clamp(EntityCountOverride, 0, MaxSlots) else MaxSlots :: number
	local WorkersReady = Self.WorkersReadyCache :: boolean
	if not WorkersReady and ExpectedWorkers > 0 then
		WorkersReady = Rasterizer.AreWorkersReady(WorkerActors)
		if WorkersReady then
			Self.WorkersReadyCache = true
		end
	end
	const PrepActor = Self.PrepActor :: Actor?

	if WorkersReady and PrepActor ~= nil then
		if Self.CullBvh ~= nil then
			Self.CullBvh = nil
		end
		Texture.SyncForFrame(Self)
		const SpriteSlice: buffer, SpriteCount: number = Self.QuadRenderer:StageSpritesToBuffer(Self, nil)
		const Rev = Storage.MutationRevision :: number?
		const StorageChanged = (Storage ~= Self.LastPrepStorage) :: boolean
		if StorageChanged or SceneCount ~= Self.LastPrepCount or Rev == nil or Rev ~= Self.LastPrepRevision then
			if StorageChanged then
				Self.PrepStorageEpoch += 1
			end
			syncPrepScene(PrepActor, Storage, SceneCount, Rev, Self.PrepStorageEpoch)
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
		Rasterizer.ClearEmpty(Self, Width, Height, WorkersReady)
		return true
	end

	if not WorkersReady then
		Self.LastGatherCpuTime = os.clock() - NowClock
		const UntexCount: number, TexCount: number =
			Geometry.Stage(Self, StageStorage, Storage, PackedCount, RawVisibleCount)
		Rasterizer.ExecuteSync(Self, UntexCount, TexCount, SpriteSlice, SpriteCount, Width, Height)
		return true
	end

	Texture.SyncForFrame(Self)

	if PackedCount <= PARALLEL_STAGE_THRESHOLD then
		Self.LastGatherCpuTime = os.clock() - NowClock
		const UntexCount: number, TexCount: number =
			Geometry.Stage(Self, StageStorage, Storage, PackedCount, RawVisibleCount)
		Self.ExpectedStageChunks = 1
		Self.ChunkUntexTris[1], Self.ChunkUntexBounds[1], Self.ChunkUntexCounts[1] =
			Self.StageOutput.UntexTris, Self.StageOutput.UntexBounds, UntexCount
		Self.ChunkTexTris[1], Self.ChunkTexBounds[1], Self.ChunkTexCounts[1] =
			Self.StageOutput.TexTris, Self.StageOutput.TexBounds, TexCount
		const OrgStart = os.clock() :: number
		RenderingRep.OrganizeForParallelism(Self, 1, Height, ExpectedWorkers)
		Rasterizer.ExecuteParallel(Self, FrameId, Width, Height, SpriteSlice, SpriteCount)
		Self.FrameInFlight = true
		Self.LastGatherCpuTime += os.clock() - OrgStart
		return true
	end

	Self.PreStagedShadowDone, Self.PreStagedShadowCount = false, 0
	Self.ActiveSpriteSlice, Self.ActiveSpriteCount = SpriteSlice, SpriteCount
	Self.RawVisibleCount, Self.ActiveSceneStorage = RawVisibleCount, Storage
	const DispatchedChunks = Geometry.DispatchParallelStage(Self, StageStorage, PackedCount, FrameId) :: number
	Self.ExpectedStageChunks, Self.FrameInFlight = DispatchedChunks, DispatchedChunks > 0
	if DispatchedChunks > 0 and Self.CullBvh ~= nil and RawVisibleCount > 0 then
		Self.StageOutput.UntexCount, Self.StageOutput.TexCount = 0, 0
		Shadows.Stage(Self.CullBvh, Storage, RawVisibleCount, Self.CameraFrame, Self.StageScratch, Self.StageOutput)
		Self.PreStagedShadowCount = Self.StageOutput.UntexCount
		Self.PreStagedShadowDone = true
	end
	Self.LastGatherCpuTime = os.clock() - NowClock
	return true
end

return Renderer
