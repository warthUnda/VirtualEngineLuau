--!strict
--!native
--!optimize 2

--[=[
	@class WorkerPrepHelper
	All-actor distributed prep helpers: executes sharded `Worker_PrepCull` and
	`Worker_PrepShadows` inside every parallel `RenderWorker` Actor, and performs
	O(K) N-way front-to-back merging + multi-chunk shadow collection on `RenderPrepWorker`.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const ConfigsFolder = SharedFolder:WaitForChild("Configs")
const RenderRoot = SharedFolder:WaitForChild("Systems"):WaitForChild("Render")

-- Libraries --
const RenderConfig = require(ConfigsFolder:WaitForChild("RenderConfig"))
const EcsConfigs = require(ConfigsFolder:WaitForChild("EcsConfigs"))
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const EntityBvh = require(RenderRoot:WaitForChild("Culling"):WaitForChild("EntityBvh"))
const ViewCulling = require(RenderRoot:WaitForChild("Culling"):WaitForChild("ViewCulling"))
const VerticeFile = require(RenderRoot:WaitForChild("Geometry"):WaitForChild("Vertice"):WaitForChild("VerticeFile"))
const Shadows = require(RenderRoot:WaitForChild("Shadows"))

-- Configs --
const COMPONENT_STRIDE = EcsConfigs.PositionStride :: number
const UNTEXTURED_STRIDE = RenderConfig.UntexturedBufferLayoutSize :: number
const TEXTURED_STRIDE = RenderConfig.RenderBufferLayoutSize :: number
const DEFAULT_WIDTH, DEFAULT_HEIGHT = RenderConfig.RenderWidth :: number, RenderConfig.RenderHeight :: number
const STAGED_CAP = math.max(
	RenderConfig.MinRenderStagedCapacity,
	DEFAULT_WIDTH * DEFAULT_HEIGHT * RenderConfig.WorkerBufferMultiplier // TEXTURED_STRIDE
) :: number
const CLIP_SCRATCH_BYTES = (RenderConfig.MaxClipPolygonVertices * 24) :: number
const VIRTUAL_SUB_BIT = 0x80000000 :: number
const SUB_INDEX_MASK = 0x7FFFFFFF :: number

-- Buffers
const EmptyBuf = buffer.create(0) :: buffer

-- Tables --
local WorkerPrepHelper = {}

-- Local Functions --
local function SliceBuffer(Src: buffer, ByteCount: number): buffer
	if ByteCount <= 0 then
		return EmptyBuf
	end
	const Out = buffer.create(ByteCount)
	buffer.copy(Out, 0, Src, 0, ByteCount)
	return Out
end

local function EnsureMergedCapacity(MergeState: any, NeededIds: number, NeededSubs: number)
	if NeededIds > MergeState.MergedIdsCap then
		const NextCap = math.max(64, NeededIds * 2) :: number
		MergeState.MergedIds = buffer.create(NextCap * 4)
		MergeState.MergedIdsCap = NextCap
	end
	const Sub = MergeState.MergedSubScratch
	if NeededSubs > Sub.Capacity then
		const NextSub = math.max(64, NeededSubs * 2) :: number
		Sub.Capacity = NextSub
		Sub.SubPositions = buffer.create(NextSub * COMPONENT_STRIDE)
		Sub.SubSizes = buffer.create(NextSub * COMPONENT_STRIDE)
		Sub.SubParentIdxs = buffer.create(NextSub * 4)
	end
end

-- Functions --
-- ============================================================================
-- 1. PER-WORKER SHARDED CULL & SHADOW PREP (RUNS ON ALL WORKER ACTORS)
-- ============================================================================

--[=[
	Allocates reusable per-worker BVH, scratch, and shadow staging state for a `RenderWorker` Actor.
	@return { [string]: any } -- Preallocated worker prep state.
]=]
function WorkerPrepHelper.CreateWorkerPrepState(): { [string]: any }
	const RowWorkDiff = buffer.create((DEFAULT_HEIGHT + 1) * 4)
	return {
		SceneStorage = nil, SceneCount = 0, SceneEpoch = -1, CullBvh = nil,
		StageScratch = {
			ScreenVertices = buffer.create(VerticeFile.MaxShapeVertices * 12),
			ProjectedShapeVerts = buffer.create(VerticeFile.MaxShapeVertices * 12),
			ProjectedVertices = buffer.create(CLIP_SCRATCH_BYTES),
			ClipBufferA = buffer.create(CLIP_SCRATCH_BYTES), ClipBufferB = buffer.create(CLIP_SCRATCH_BYTES),
		},
		StageOutput = {
			UntexTris = buffer.create(STAGED_CAP * UNTEXTURED_STRIDE), UntexBounds = buffer.create(STAGED_CAP * 4),
			UntexCount = 0, MaxUntex = STAGED_CAP,
			TexTris = EmptyBuf, TexBounds = EmptyBuf, TexCount = 0, MaxTex = 0, RowWorkDiff = RowWorkDiff,
		},
	}
end

--[=[
	Updates a worker Actor's scene buffer references while preserving storage identity per `Epoch`.
	@param State any -- Worker prep state table.
	@param Pos buffer -- Position component buffer.
	@param Size buffer -- Size component buffer.
	@param Dir buffer -- Direction component buffer.
	@param Vis buffer -- Visual component buffer.
	@param Prop buffer -- Settings component buffer.
	@param Ver buffer? -- Optional entity version buffer.
	@param Count number -- Active scene entity count.
	@param Rev number? -- Optional storage mutation revision.
	@param Epoch number -- Monotonic storage identity epoch.
]=]
function WorkerPrepHelper.ApplyWorkerScene(
	State: any, Pos: buffer, Size: buffer, Dir: buffer, Vis: buffer, Prop: buffer,
	Ver: buffer?, Count: number, Rev: number?, Epoch: number
)
	local Storage = State.SceneStorage
	if Storage == nil or Epoch ~= State.SceneEpoch then
		Storage = { Position = Pos, Size = Size, Direction = Dir, Visual = Vis, Settings = Prop, Orientation = EmptyBuf }
		State.SceneStorage, State.SceneEpoch = Storage, Epoch
	else
		Storage.Position, Storage.Size, Storage.Direction, Storage.Visual, Storage.Settings = Pos, Size, Dir, Vis, Prop
	end
	Storage.VersionBuffer, Storage.MutationRevision, State.SceneCount = Ver, Rev, Count
end

--[=[
	Executes sharded `Worker_PrepCull` and `Worker_PrepShadows` for `(WorkerIdx, WorkerCount)`
	inside a parallel `RenderWorker` Actor, returning compact active-byte slices for `RenderPrepWorker`.
	@param State any -- Worker prep state table.
	@param WorkerIdx number -- 1-based worker shard index.
	@param WorkerCount number -- Total parallel worker Actor count.
	@param Cam any -- Active unpacked `CameraFrame`.
	@param ClockTime number -- Active clock time in hours.
	@return (buffer, buffer, number, buffer, buffer, buffer, number, buffer, buffer, number, number)
]=]
function WorkerPrepHelper.RunShardedPrep(
	State: any, WorkerIdx: number, WorkerCount: number, Cam: any, ClockTime: number
): (buffer, buffer, number, buffer, buffer, buffer, number, buffer, buffer, number, number)
	const Storage = State.SceneStorage :: EcsTypes.EcsStorageTable?
	const SceneCount = State.SceneCount :: number
	const Epoch = State.SceneEpoch :: number
	if Storage == nil or SceneCount <= 0 or WorkerCount <= 0 then
		return EmptyBuf, EmptyBuf, 0, EmptyBuf, EmptyBuf, EmptyBuf, 0, EmptyBuf, EmptyBuf, 0, Epoch
	end

	debug.profilebegin("Worker_PrepCull")
	local CullBvh = State.CullBvh
	if CullBvh == nil then
		CullBvh = EntityBvh.new(SceneCount)
		State.CullBvh = CullBvh
	end
	EntityBvh.Update(CullBvh, Storage, SceneCount)
	const RawVisible = EntityBvh.Cull(CullBvh, Cam, WorkerIdx, WorkerCount) :: number
	const SortedIds, CullCount, SubScratch, SortedDepths =
		ViewCulling.PrepareFrontToBack(CullBvh, Storage, RawVisible, Cam)
	const SubCount = SubScratch.SubCount :: number
	debug.profileend()

	local ShadowCount = 0 :: number
	if RawVisible > 0 then
		debug.profilebegin("Worker_PrepShadows")
		const Out = State.StageOutput
		Out.UntexCount, Out.TexCount = 0, 0
		Shadows.Stage(CullBvh, Storage, RawVisible, Cam, State.StageScratch, Out, ClockTime)
		ShadowCount = Out.UntexCount :: number
		debug.profileend()
	end

	return SliceBuffer(SortedIds, CullCount * 4), SliceBuffer(SortedDepths, CullCount * 4), CullCount,
		SliceBuffer(SubScratch.SubPositions, SubCount * COMPONENT_STRIDE),
		SliceBuffer(SubScratch.SubSizes, SubCount * COMPONENT_STRIDE),
		SliceBuffer(SubScratch.SubParentIdxs, SubCount * 4), SubCount,
		SliceBuffer(State.StageOutput.UntexTris, ShadowCount * UNTEXTURED_STRIDE),
		SliceBuffer(State.StageOutput.UntexBounds, ShadowCount * 4), ShadowCount, Epoch
end

-- ============================================================================
-- 2. PREP-ACTOR N-WAY CULL MERGE & MULTI-CHUNK SHADOW COLLECTION
-- ============================================================================

--[=[
	Allocates reusable chunk storage and N-way merge scratch buffers on `RenderPrepWorker`.
	@param MaxWorkers number -- Maximum worker Actor slots.
	@return { [string]: any } -- Preallocated merge state table.
]=]
function WorkerPrepHelper.CreateMergeState(MaxWorkers: number): { [string]: any }
	const Slots = math.max(1, MaxWorkers) :: number
	const Chunks = table.create(Slots) :: { any }
	for i = 1, Slots do
		Chunks[i] = {
			FrameId = -1, Epoch = -1, Width = 0, Height = 0,
			Ids = EmptyBuf, Depths = EmptyBuf, CullCount = 0,
			SubPos = EmptyBuf, SubSize = EmptyBuf, SubParents = EmptyBuf, SubCount = 0,
			ShadowTris = EmptyBuf, ShadowBounds = EmptyBuf, ShadowCount = 0,
		}
	end
	return {
		MaxWorkers = Slots, LatestFrameId = -1, Chunks = Chunks,
		Cursors = table.create(Slots, 0), SubOffsets = table.create(Slots, 0), ActiveIndices = table.create(Slots, 0),
		MergedIds = buffer.create(64 * 4), MergedIdsCap = 64,
		MergedSubScratch = {
			Capacity = 0, SubCount = 0, SubPositions = EmptyBuf, SubSizes = EmptyBuf, SubParentIdxs = EmptyBuf,
			MassiveIdxs = EmptyBuf, MassiveDepths = EmptyBuf,
		},
	}
end

--[=[
	Clears all cached worker prep chunks (invoked on storage epoch change, empty scene, or reset).
	@param MergeState any -- Prep merge state table.
]=]
function WorkerPrepHelper.ClearMergeState(MergeState: any)
	MergeState.LatestFrameId = -1
	const Chunks = MergeState.Chunks
	for i = 1, MergeState.MaxWorkers do
		const Chunk = Chunks[i]
		Chunk.FrameId, Chunk.Epoch, Chunk.CullCount, Chunk.SubCount, Chunk.ShadowCount = -1, -1, 0, 0, 0
	end
end

--[=[
	Stores a single worker Actor's returned sharded cull and shadow buffers for next frame's `OrganizeItems`.
	@param MergeState any -- Prep merge state table.
	@param FrameId number -- Frame identifier that produced this chunk.
	@param WorkerIdx number -- 1-based worker Actor index.
	@param Ids buffer -- Compact sorted `u32` entity key slice.
	@param Depths buffer -- Compact sorted `f32` front-depth slice.
	@param CullCount number -- Number of entries in `Ids`.
	@param SubPos buffer -- Compact virtual sub-cell positions slice.
	@param SubSize buffer -- Compact virtual sub-cell sizes slice.
	@param SubParents buffer -- Compact virtual sub-cell parent indices slice.
	@param SubCount number -- Number of virtual sub-cells in this chunk.
	@param ShadowTris buffer -- Compact untextured shadow triangles slice.
	@param ShadowBounds buffer -- Compact shadow scanline bounds slice.
	@param ShadowCount number -- Number of shadow triangles in this chunk.
	@param Width number -- Frame width at which shadows were projected.
	@param Height number -- Frame height at which shadows were projected.
	@param Epoch number -- Storage identity epoch for this chunk.
]=]
function WorkerPrepHelper.StoreWorkerChunk(
	MergeState: any, FrameId: number, WorkerIdx: number,
	Ids: buffer, Depths: buffer, CullCount: number,
	SubPos: buffer, SubSize: buffer, SubParents: buffer, SubCount: number,
	ShadowTris: buffer, ShadowBounds: buffer, ShadowCount: number,
	Width: number, Height: number, Epoch: number
)
	if WorkerIdx < 1 or WorkerIdx > MergeState.MaxWorkers then
		return
	end
	const Chunk = MergeState.Chunks[WorkerIdx]
	if FrameId < Chunk.FrameId then
		return
	end
	Chunk.FrameId, Chunk.Epoch, Chunk.Width, Chunk.Height = FrameId, Epoch, Width, Height
	Chunk.Ids, Chunk.Depths, Chunk.CullCount = Ids, Depths, CullCount
	Chunk.SubPos, Chunk.SubSize, Chunk.SubParents, Chunk.SubCount = SubPos, SubSize, SubParents, SubCount
	Chunk.ShadowTris, Chunk.ShadowBounds, Chunk.ShadowCount = ShadowTris, ShadowBounds, ShadowCount
	if FrameId > MergeState.LatestFrameId then
		MergeState.LatestFrameId = FrameId
	end
end

--[=[
	Merges all returned worker cull chunks via O(K) N-way front-to-back merge and populates
	multi-chunk shadow scatter arrays directly without copying shadow triangle buffers.
	@param MergeState any -- Prep merge state table.
	@param ExpectedEpoch number -- Active storage identity epoch.
	@param Width number -- Active frame width in pixels.
	@param Height number -- Active frame height in pixels.
	@param ChunkUntexTris { buffer } -- Output shadow chunk triangle buffer array.
	@param ChunkUntexBounds { buffer } -- Output shadow chunk bounds buffer array.
	@param ChunkUntexCounts { number } -- Output shadow chunk counts array.
	@param ChunkTexTris { buffer } -- Output textured chunk buffer array (zeroed for shadow pass).
	@param ChunkTexBounds { buffer } -- Output textured chunk bounds array.
	@param ChunkTexCounts { number } -- Output textured chunk counts array.
	@return (boolean, buffer, number, any, number) -- `(HasData, MergedIds, TotalCull, MergedSubScratch, ShadowChunkCount)`.
]=]
function WorkerPrepHelper.MergeChunks(
	MergeState: any, ExpectedEpoch: number, Width: number, Height: number,
	ChunkUntexTris: { buffer }, ChunkUntexBounds: { buffer }, ChunkUntexCounts: { number },
	ChunkTexTris: { buffer }, ChunkTexBounds: { buffer }, ChunkTexCounts: { number }
): (boolean, buffer, number, any, number)
	const LatestFrame = MergeState.LatestFrameId :: number
	if LatestFrame < 0 then
		return false, EmptyBuf, 0, MergeState.MergedSubScratch, 0
	end

	const Chunks, ActiveIndices = MergeState.Chunks, MergeState.ActiveIndices
	const Cursors, SubOffsets = MergeState.Cursors, MergeState.SubOffsets
	local ValidWorkers, ActiveCullStreams, TotalCull, TotalSub, ShadowChunks = 0, 0, 0, 0, 0

	for w = 1, MergeState.MaxWorkers do
		const Chunk = Chunks[w]
		if Chunk.Epoch ~= ExpectedEpoch or Chunk.FrameId < 0 then
			continue
		end
		ValidWorkers += 1
		if Chunk.CullCount > 0 then
			ActiveCullStreams += 1
			ActiveIndices[ActiveCullStreams] = w
			Cursors[w] = 0
			SubOffsets[w] = TotalSub
			TotalCull += Chunk.CullCount
			TotalSub += Chunk.SubCount
		end
		if Chunk.ShadowCount > 0 and Chunk.Width == Width and Chunk.Height == Height then
			ShadowChunks += 1
			ChunkUntexTris[ShadowChunks], ChunkUntexBounds[ShadowChunks], ChunkUntexCounts[ShadowChunks] =
				Chunk.ShadowTris, Chunk.ShadowBounds, Chunk.ShadowCount
			ChunkTexTris[ShadowChunks], ChunkTexBounds[ShadowChunks], ChunkTexCounts[ShadowChunks] =
				EmptyBuf, EmptyBuf, 0
		end
	end

	if ValidWorkers == 0 then
		return false, EmptyBuf, 0, MergeState.MergedSubScratch, 0
	end
	if TotalCull <= 0 then
		MergeState.MergedSubScratch.SubCount = 0
		return true, EmptyBuf, 0, MergeState.MergedSubScratch, ShadowChunks
	end

	EnsureMergedCapacity(MergeState, TotalCull, TotalSub)
	const MergedSub = MergeState.MergedSubScratch
	MergedSub.SubCount = TotalSub
	if TotalSub > 0 then
		for s = 1, ActiveCullStreams do
			const Chunk = Chunks[ActiveIndices[s]]
			const SubCount = Chunk.SubCount :: number
			if SubCount > 0 then
				const Base = SubOffsets[ActiveIndices[s]] :: number
				buffer.copy(MergedSub.SubPositions, Base * COMPONENT_STRIDE, Chunk.SubPos, 0, SubCount * COMPONENT_STRIDE)
				buffer.copy(MergedSub.SubSizes, Base * COMPONENT_STRIDE, Chunk.SubSize, 0, SubCount * COMPONENT_STRIDE)
				buffer.copy(MergedSub.SubParentIdxs, Base * 4, Chunk.SubParents, 0, SubCount * 4)
			end
		end
	end

	const OutIds = MergeState.MergedIds
	for OutSlot = 0, TotalCull - 1 do
		local BestW, BestDepth = 0, math.huge
		for s = 1, ActiveCullStreams do
			const w = ActiveIndices[s]
			const Cursor = Cursors[w]
			const Chunk = Chunks[w]
			if Cursor < Chunk.CullCount then
				const Depth = buffer.readf32(Chunk.Depths, Cursor * 4)
				if BestW == 0 or Depth < BestDepth then
					BestDepth, BestW = Depth, w
				end
			end
		end
		const BestCursor = Cursors[BestW]
		Cursors[BestW] = BestCursor + 1
		local Key = buffer.readu32(Chunks[BestW].Ids, BestCursor * 4)
		if bit32.btest(Key, VIRTUAL_SUB_BIT) then
			Key = bit32.bor(VIRTUAL_SUB_BIT, bit32.band(Key, SUB_INDEX_MASK) + SubOffsets[BestW])
		end
		buffer.writeu32(OutIds, OutSlot * 4, Key)
	end

	return true, OutIds, TotalCull, MergedSub, ShadowChunks
end

return WorkerPrepHelper
