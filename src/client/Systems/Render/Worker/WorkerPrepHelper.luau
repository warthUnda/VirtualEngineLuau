--!strict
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
const SharedRenderRoot = SharedFolder:WaitForChild("Systems"):WaitForChild("Render")
const RenderRoot = script.Parent.Parent

-- Libraries --
const RenderConfig = require(ConfigsFolder:WaitForChild("RenderConfig"))
const EcsConfigs = require(ConfigsFolder:WaitForChild("EcsConfigs"))
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const EntityBvh = require(SharedRenderRoot:WaitForChild("Culling"):WaitForChild("EntityBvh"))
const ViewCulling = require(SharedRenderRoot:WaitForChild("Culling"):WaitForChild("ViewCulling"))
const VerticeFile =
	require(SharedRenderRoot:WaitForChild("Geometry"):WaitForChild("Vertice"):WaitForChild("VerticeFile"))
const Shadows = require(RenderRoot:WaitForChild("Shadows"))

-- Configs --
const COMPONENT_STRIDE = EcsConfigs.PositionStride :: number
const UNTEXTURED_STRIDE = RenderConfig.UntexturedBufferLayoutSize :: number
const TEXTURED_STRIDE = RenderConfig.RenderBufferLayoutSize :: number
const DEFAULT_WIDTH, DEFAULT_HEIGHT = RenderConfig.RenderWidth :: number, RenderConfig.RenderHeight :: number
const INITIAL_SHADOW_TRIS = 256 :: number
const OUT_BUCKET_BYTES = 256 :: number
const CLIP_SCRATCH_BYTES = (RenderConfig.MaxClipPolygonVertices * 24) :: number
const VIRTUAL_SUB_BIT = 0x80000000 :: number
const SUB_INDEX_MASK = 0x7FFFFFFF :: number

-- Buffers
const EmptyBuf = buffer.create(0) :: buffer

-- Tables --
local WorkerPrepHelper = {}

-- Local Functions --
local function CopyIntoBucketBuf(Prev: buffer, Src: buffer, ByteCount: number): buffer
	if ByteCount <= 0 then
		return EmptyBuf
	end
	local Dst = Prev
	if buffer.len(Dst) < ByteCount then
		const Bucket = OUT_BUCKET_BYTES * ((ByteCount + OUT_BUCKET_BYTES - 1) // OUT_BUCKET_BYTES) :: number
		Dst = buffer.create(math.max(OUT_BUCKET_BYTES, Bucket))
	end
	buffer.copy(Dst, 0, Src, 0, ByteCount)
	return Dst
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
function WorkerPrepHelper.CreateWorkerPrepState(SharedScratch: any?): { [string]: any }
	const RowWorkDiff = buffer.create((DEFAULT_HEIGHT + 1) * 4)
	return {
		SceneStorage = nil, SceneCount = 0, SceneEpoch = -1, CullBvh = nil,
		RootNodes = buffer.create(32 * 4), RootCount = 0, BvhSyncedEpoch = -1, BvhSyncedRev = -2,
		OutIds = EmptyBuf, OutDepths = EmptyBuf,
		OutSubPos = EmptyBuf, OutSubSize = EmptyBuf, OutSubParents = EmptyBuf,
		OutShadowTris = EmptyBuf, OutShadowBounds = EmptyBuf,
		ShadowWorldBuf = buffer.create(4096),
		StageScratch = SharedScratch or {
			ScreenVertices = buffer.create(VerticeFile.MaxShapeVertices * 12),
			ProjectedShapeVerts = buffer.create(VerticeFile.MaxShapeVertices * 12),
			ProjectedVertices = buffer.create(CLIP_SCRATCH_BYTES),
			ClipBufferA = buffer.create(CLIP_SCRATCH_BYTES), ClipBufferB = buffer.create(CLIP_SCRATCH_BYTES),
		},
		StageOutput = {
			UntexTris = buffer.create(INITIAL_SHADOW_TRIS * UNTEXTURED_STRIDE),
			UntexBounds = buffer.create(INITIAL_SHADOW_TRIS * 4),
			UntexCount = 0, MaxUntex = INITIAL_SHADOW_TRIS,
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
--[=[
	Synchronizes a worker Actor's pre-built `EntityBvh` buffers and cracked `<= 32` subtree roots
	from `RenderPrepWorker` so `RunShardedPrep` skips duplicate `EntityBvh.Update` rebuilds/refits.
	@param State any -- Worker prep state table.
	@param Nodes buffer -- Built BVH nodes slice (`NodeCount * 32` bytes).
	@param Bounds buffer -- Leaf-ordered bounds slice (`ItemCount * 24` bytes).
	@param Ids buffer -- Leaf-ordered entity IDs slice (`ItemCount * 4` bytes).
	@param NodeCount number -- Active BVH node count.
	@param ItemCount number -- Active BVH item count.
	@param RootNodes buffer -- Cracked `u32` subtree root node index buffer.
	@param RootCount number -- Number of active subtree roots (`0 .. 32`).
	@param Epoch number -- Monotonic scene storage epoch.
	@param Rev number? -- Synced storage mutation revision.
]=]
function WorkerPrepHelper.ApplyWorkerBvh(
	State: any,
	Nodes: buffer, Bounds: buffer, Ids: buffer,
	NodeCount: number, ItemCount: number,
	RootNodes: buffer, RootCount: number,
	Epoch: number, Rev: number?
)
	local CullBvh = State.CullBvh
	if CullBvh == nil or CullBvh.Capacity < ItemCount then
		CullBvh = EntityBvh.new(math.max(ItemCount, 16))
		State.CullBvh = CullBvh
	end
	const Tree = CullBvh.Tree
	const NodeBytes = (NodeCount * 32) :: number
	if buffer.len(Tree.Nodes) < NodeBytes then
		Tree.Nodes = buffer.create(NodeBytes)
	end
	if NodeBytes > 0 then
		buffer.copy(Tree.Nodes, 0, Nodes, 0, NodeBytes)
	end
	if ItemCount > 0 then
		buffer.copy(Tree.Bounds, 0, Bounds, 0, ItemCount * 24)
		buffer.copy(Tree.Ids, 0, Ids, 0, ItemCount * 4)
	end
	Tree.NodeCount, Tree.ItemCount = NodeCount, ItemCount
	const ClampedRoots = math.clamp(RootCount, 0, 32) :: number
	if ClampedRoots > 0 then
		buffer.copy(State.RootNodes, 0, RootNodes, 0, ClampedRoots * 4)
	end
	State.RootCount = ClampedRoots
	State.BvhSyncedEpoch, State.BvhSyncedRev = Epoch, Rev or -1
	const Storage = State.SceneStorage :: EcsTypes.EcsStorageTable?
	const SceneCount = State.SceneCount :: number
	if SceneCount > CullBvh.EntityMetaCap then
		const NextMeta = math.max(16, SceneCount * 2) :: number
		CullBvh.SlotByEntity = buffer.create(NextMeta * 4)
		CullBvh.SyncedVersions = buffer.create(NextMeta * 4)
		CullBvh.EntityMetaCap = NextMeta
	end
	if SceneCount > 0 then
		buffer.fill(CullBvh.SlotByEntity, 0, 0xFF, SceneCount * 4)
		if Storage ~= nil and Storage.VersionBuffer ~= nil then
			buffer.copy(CullBvh.SyncedVersions, 0, Storage.VersionBuffer, 0, SceneCount * 4)
		end
	end
	for Slot = 0, ItemCount - 1 do
		const EntityIdx = buffer.readu32(Tree.Ids, Slot * 4) :: number
		if EntityIdx < CullBvh.EntityMetaCap then
			buffer.writei32(CullBvh.SlotByEntity, EntityIdx * 4, Slot)
		end
	end
	CullBvh.LastStorage = Storage
	CullBvh.LastMutationRevision = Rev or -1
	CullBvh.LastEntityCount = SceneCount
	CullBvh.RefitCount = 0
	CullBvh.Signature = 1
end

--[=[
	Updates cracked `<= 32` subtree root indices on a worker Actor after camera travel without re-copying the BVH.
	@param State any -- Worker prep state table.
	@param RootNodes buffer -- Cracked `u32` subtree root node index buffer.
	@param RootCount number -- Number of active subtree roots (`0 .. 32`).
	@param Epoch number -- Monotonic scene storage epoch.
]=]
function WorkerPrepHelper.ApplyWorkerSubtrees(State: any, RootNodes: buffer, RootCount: number, Epoch: number)
	if Epoch ~= State.BvhSyncedEpoch and Epoch ~= State.SceneEpoch then
		return
	end
	const ClampedRoots = math.clamp(RootCount, 0, 32) :: number
	if ClampedRoots > 0 then
		buffer.copy(State.RootNodes, 0, RootNodes, 0, ClampedRoots * 4)
	end
	State.RootCount = ClampedRoots
end

function WorkerPrepHelper.RunShardedPrep(
	State: any, WorkerIdx: number, WorkerCount: number, Cam: any, ClockTime: number, SubtreeMask: number?
): (buffer, buffer, number, buffer, buffer, buffer, number, buffer, buffer, number, number, number?, number)
	const Storage = State.SceneStorage :: EcsTypes.EcsStorageTable?
	const SceneCount = State.SceneCount :: number
	const Epoch = State.SceneEpoch :: number
	if Storage == nil or SceneCount <= 0 or WorkerCount <= 0 then
		return EmptyBuf, EmptyBuf, 0, EmptyBuf, EmptyBuf, EmptyBuf, 0, EmptyBuf, EmptyBuf, 0, Epoch, SubtreeMask, 0
	end

	const UseSubtreeMask = (
		SubtreeMask ~= nil and State.CullBvh ~= nil and State.BvhSyncedEpoch == Epoch and State.RootCount > 0
	) :: boolean
	if UseSubtreeMask and (SubtreeMask :: number) == 0 then
		return EmptyBuf, EmptyBuf, 0, EmptyBuf, EmptyBuf, EmptyBuf, 0, EmptyBuf, EmptyBuf, 0, Epoch, 0, 0
	end

	const PrepStart = os.clock() :: number
	debug.profilebegin("Worker_PrepCull")
	local CullBvh = State.CullBvh
	if CullBvh == nil then
		CullBvh = EntityBvh.new(SceneCount)
		State.CullBvh = CullBvh
	end
	const CurRev = (Storage.MutationRevision or -1) :: number
	if not UseSubtreeMask or State.BvhSyncedRev ~= CurRev then
		if UseSubtreeMask then
			CullBvh.RefitCount = 0
		end
		EntityBvh.Update(CullBvh, Storage, SceneCount)
		State.BvhSyncedRev = CurRev
	end
	const RawVisible = (if UseSubtreeMask
		then EntityBvh.Cull(CullBvh, Cam, nil, nil, State.RootNodes, State.RootCount, SubtreeMask)
		else EntityBvh.Cull(CullBvh, Cam, WorkerIdx, WorkerCount)) :: number
	const SortedIds, CullCount, SubScratch, SortedDepths =
		ViewCulling.PrepareFrontToBack(CullBvh, Storage, RawVisible, Cam)
	const SubCount = SubScratch.SubCount :: number
	debug.profileend()

	local ShadowBytes = 0 :: number
	if CullBvh.Tree.NodeCount > 0 then
		debug.profilebegin("Worker_PrepShadows")
		local ShardCasterCap = math.max(1, (RenderConfig.ShadowMaxCasters + WorkerCount - 1) // WorkerCount) :: number
		if UseSubtreeMask then
			const RootTotal = math.max(1, State.RootCount :: number) :: number
			const MaskVal = SubtreeMask :: number
			local ActiveBits = 0 :: number
			for b = 0, RootTotal - 1 do
				if bit32.btest(MaskVal, bit32.lshift(1, b)) then
					ActiveBits += 1
				end
			end
			ShardCasterCap = math.clamp(
				math.ceil((RenderConfig.ShadowMaxCasters * ActiveBits) / RootTotal),
				1,
				RenderConfig.ShadowMaxCasters
			)
		end
		const PackedBuf: buffer, PackedBytes: number = Shadows.CollectWorldPolygons(
			CullBvh,
			Storage,
			Cam,
			State.ShadowWorldBuf,
			ClockTime,
			ShardCasterCap,
			if UseSubtreeMask then nil else WorkerIdx,
			if UseSubtreeMask then nil else WorkerCount,
			if UseSubtreeMask then State.RootNodes else nil,
			if UseSubtreeMask then State.RootCount else nil,
			if UseSubtreeMask then SubtreeMask else nil
		)
		State.ShadowWorldBuf = PackedBuf
		ShadowBytes = PackedBytes
		debug.profileend()
	end

	const IdsOut = CopyIntoBucketBuf(State.OutIds, SortedIds, CullCount * 4)
	const DepthsOut = CopyIntoBucketBuf(State.OutDepths, SortedDepths, CullCount * 4)
	const SubPosOut = CopyIntoBucketBuf(State.OutSubPos, SubScratch.SubPositions, SubCount * COMPONENT_STRIDE)
	const SubSizeOut = CopyIntoBucketBuf(State.OutSubSize, SubScratch.SubSizes, SubCount * COMPONENT_STRIDE)
	const SubParentsOut = CopyIntoBucketBuf(State.OutSubParents, SubScratch.SubParentIdxs, SubCount * 4)
	const ShadowPolysOut = CopyIntoBucketBuf(State.OutShadowTris, State.ShadowWorldBuf, ShadowBytes)
	if CullCount > 0 then State.OutIds, State.OutDepths = IdsOut, DepthsOut end
	if SubCount > 0 then State.OutSubPos, State.OutSubSize, State.OutSubParents = SubPosOut, SubSizeOut, SubParentsOut end
	if ShadowBytes > 0 then State.OutShadowTris = ShadowPolysOut end

	const PrepTicks = math.max(1, math.floor((os.clock() - PrepStart) * 1e7 + 0.5)) :: number
	return IdsOut, DepthsOut, CullCount,
		SubPosOut, SubSizeOut, SubParentsOut, SubCount,
		ShadowPolysOut, EmptyBuf, ShadowBytes, Epoch,
		if UseSubtreeMask then SubtreeMask else nil, PrepTicks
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
		if Chunk.Epoch ~= ExpectedEpoch or Chunk.FrameId ~= LatestFrame then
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
		if Chunk.ShadowCount > 0 then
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
