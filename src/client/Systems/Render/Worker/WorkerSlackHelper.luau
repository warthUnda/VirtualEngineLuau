--!strict
--!optimize 2

--[=[
	WorkerSlackHelper
	Centralizes authoritative EntityBvh maintenance on RenderPrepWorker, cracks
	the BVH into <= 32 camera-focused disjoint subtrees, and water-fills next-frame
	Prep (Culling + Shadows) onto worker slack using cache-sticky LPT scheduling.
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
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const Bvh = require(SharedRenderRoot:WaitForChild("Culling"):WaitForChild("Bvh"))
const EntityBvh = require(SharedRenderRoot:WaitForChild("Culling"):WaitForChild("EntityBvh"))
const RasterInfoBuffer = require(RenderRoot:WaitForChild("Rasterizer"):WaitForChild("RasterInfoBuffer"))

-- Configs --
const MAX_SUBTREES = 32 :: number
const MAX_WORKERS = RenderConfig.MaxWorkerSlots :: number
const NODE_STRIDE = 32 :: number
const NODE_FIRST = 12 :: number
const NODE_MAX = 16 :: number
const NODE_COUNT = 28 :: number
const BOUNDS_STRIDE = 24 :: number
const DEFAULT_SUBTREE_TICKS = 800 :: number
const RECRACK_DIST_SQ = 64 :: number
const SLICE_BUCKET_BYTES = 1024 :: number

export type SlackState = {
	RootNodes: buffer,
	SubtreeCount: number,
	SubtreeCosts: { number },
	SubtreeOwners: { number },
	BandLoads: { number },
	WorkerExtraTicks: { number },
	WorkerMasks: { number },
	BvhEpoch: number,
	BvhRev: number,
	BvhNodeCount: number,
	BvhItemCount: number,
	LastCrackPos: vector,
	SyncNodesBuf: buffer,
	SyncBoundsBuf: buffer,
	SyncIdsBuf: buffer,
	SyncRootsBuf: buffer,
}

-- Buffers
const EmptyBuf = buffer.create(0) :: buffer

-- Tables --
const CandNodes = table.create(MAX_SUBTREES, 0) :: { number }
const CandPrios = table.create(MAX_SUBTREES, 0) :: { number }
const ScratchOrder = table.create(MAX_SUBTREES, 0) :: { number }
const ScratchTotals = table.create(MAX_WORKERS, 0) :: { number }

local WorkerSlackHelper = {}

-- Local Functions --
local function CopySliceBucketed(Prev: buffer, Src: buffer, ActiveBytes: number): buffer
	if ActiveBytes <= 0 then
		return EmptyBuf
	end
	local Dst = Prev
	const Bucket = ((ActiveBytes + SLICE_BUCKET_BYTES - 1) // SLICE_BUCKET_BYTES) * SLICE_BUCKET_BYTES :: number
	if buffer.len(Dst) < ActiveBytes or buffer.len(Dst) > Bucket + SLICE_BUCKET_BYTES then
		Dst = buffer.create(math.max(SLICE_BUCKET_BYTES, Bucket))
	end
	buffer.copy(Dst, 0, Src, 0, ActiveBytes)
	return Dst
end

local function ComputeSplitPriority(Nodes: buffer, NodeIdx: number, CamPos: vector): number
	const Off = (NodeIdx * NODE_STRIDE) :: number
	if buffer.readu16(Nodes, Off + NODE_COUNT) > 0 then
		return 0
	end
	const MinX: number, MinY: number, MinZ: number =
		buffer.readf32(Nodes, Off), buffer.readf32(Nodes, Off + 4), buffer.readf32(Nodes, Off + 8)
	const MaxX: number, MaxY: number, MaxZ: number =
		buffer.readf32(Nodes, Off + NODE_MAX),
		buffer.readf32(Nodes, Off + NODE_MAX + 4),
		buffer.readf32(Nodes, Off + NODE_MAX + 8)
	const Extent = ((MaxX - MinX) + (MaxY - MinY) + (MaxZ - MinZ) + 1) :: number
	const DX = math.max(MinX - CamPos.x, 0, CamPos.x - MaxX) :: number
	const DY = math.max(MinY - CamPos.y, 0, CamPos.y - MaxY) :: number
	const DZ = math.max(MinZ - CamPos.z, 0, CamPos.z - MaxZ) :: number
	const Dist = math.sqrt(DX * DX + DY * DY + DZ * DZ) :: number
	return Extent / (Dist + 12)
end

-- Functions --

-- ============================================================================
-- 1. STATE & SUBTREE CRACKING
-- ============================================================================

--[=[
	Allocates persistent scheduling and BVH sync scratch state for `RenderPrepWorker`.

	@param MaxWorkers number -- Maximum supported worker count.
	@return SlackState -- Initialized slack scheduler state.
]=]
function WorkerSlackHelper.CreateSlackState(MaxWorkers: number): SlackState
	const Slots = math.max(1, MaxWorkers) :: number
	return {
		RootNodes = buffer.create(MAX_SUBTREES * 4),
		SubtreeCount = 0,
		SubtreeCosts = table.create(MAX_SUBTREES, DEFAULT_SUBTREE_TICKS),
		SubtreeOwners = table.create(MAX_SUBTREES, 0),
		BandLoads = table.create(Slots, 0),
		WorkerExtraTicks = table.create(Slots, 0),
		WorkerMasks = table.create(Slots, 0),
		BvhEpoch = -1,
		BvhRev = -2,
		BvhNodeCount = -1,
		BvhItemCount = -1,
		LastCrackPos = vector.create(1e9, 1e9, 1e9),
		SyncNodesBuf = EmptyBuf,
		SyncBoundsBuf = EmptyBuf,
		SyncIdsBuf = EmptyBuf,
		SyncRootsBuf = buffer.create(MAX_SUBTREES * 4),
	}
end

--[=[
	Cracks the top of `Tree` into `<= MaxSubtrees` disjoint node indices prioritized
	by world extent over camera distance so nearby dense clusters split finest.

	@param Tree Bvh.Tree -- Built BVH tree.
	@param CamPos vector -- Camera world position.
	@param OutRootNodes buffer -- Destination `u32` node-index buffer (`>= 128` bytes).
	@param MaxSubtrees number? -- Optional subtree ceiling (`1..32`, defaults to `32`).
	@return number -- Number of disjoint subtree roots written.
]=]
function WorkerSlackHelper.CollectSubtrees(
	Tree: Bvh.Tree,
	CamPos: vector,
	OutRootNodes: buffer,
	MaxSubtrees: number?
): number
	if Tree.NodeCount <= 0 then
		return 0
	end
	const Limit = math.clamp(MaxSubtrees or MAX_SUBTREES, 1, MAX_SUBTREES) :: number
	const Nodes = Tree.Nodes
	local Count = 1 :: number
	CandNodes[1] = 0
	CandPrios[1] = ComputeSplitPriority(Nodes, 0, CamPos)

	while Count < Limit do
		local BestSlot: number, BestPrio: number = 0, 0
		for Slot = 1, Count do
			const Prio = CandPrios[Slot] :: number
			if Prio > BestPrio then
				BestPrio, BestSlot = Prio, Slot
			end
		end
		if BestSlot == 0 then
			break
		end
		const ParentIdx = CandNodes[BestSlot] :: number
		const LeftIdx = buffer.readu32(Nodes, ParentIdx * NODE_STRIDE + NODE_FIRST) :: number
		const RightIdx = (LeftIdx + 1) :: number
		Count += 1
		CandNodes[BestSlot] = LeftIdx
		CandPrios[BestSlot] = ComputeSplitPriority(Nodes, LeftIdx, CamPos)
		CandNodes[Count] = RightIdx
		CandPrios[Count] = ComputeSplitPriority(Nodes, RightIdx, CamPos)
	end

	for Slot = 1, Count do
		buffer.writeu32(OutRootNodes, (Slot - 1) * 4, CandNodes[Slot])
	end
	return Count
end

-- ============================================================================
-- 2. CACHE-STICKY LPT WATER-FILLING & TIMING FEEDBACK
-- ============================================================================

--[=[
	Assigns disjoint `u32` subtree bitmasks onto worker slack above `BandLoads`
	using Longest-Processing-Time water-filling with critical-path cache affinity
	so hot horizon workers receive `0` prep work while stable slack workers keep
	warm `Shadows` caster caches.

	@param BandLoads { number } -- Per-worker `Stage + Raster` cost estimates.
	@param WorkerCount number -- Active worker count.
	@param SubtreeCosts { number } -- Per-subtree empirical `Prep` cost estimates.
	@param SubtreeCount number -- Active subtree count (`0..32`).
	@param SubtreeOwners { number } -- In/out last-owner worker index per subtree.
	@param OutMasks { number } -- Output `u32` bitmask per worker (`1..WorkerCount`).
]=]
function WorkerSlackHelper.AssignSlackMasks(
	BandLoads: { number },
	WorkerCount: number,
	SubtreeCosts: { number },
	SubtreeCount: number,
	SubtreeOwners: { number },
	OutMasks: { number }
)
	local TotalCombined = 0 :: number
	local MaxBandLoad = 0 :: number
	for w = 1, WorkerCount do
		OutMasks[w] = 0
		const Load = math.max(0, BandLoads[w] or 0) :: number
		ScratchTotals[w] = Load
		TotalCombined += Load
		if Load > MaxBandLoad then
			MaxBandLoad = Load
		end
	end
	if WorkerCount <= 0 or SubtreeCount <= 0 then
		return
	end

	for s = 1, SubtreeCount do
		ScratchOrder[s] = s
		TotalCombined += math.max(1, SubtreeCosts[s] or DEFAULT_SUBTREE_TICKS)
	end
	for i = 2, SubtreeCount do
		const Key = ScratchOrder[i] :: number
		const KeyCost = (SubtreeCosts[Key] or DEFAULT_SUBTREE_TICKS) :: number
		local j = (i - 1) :: number
		while j >= 1 and (SubtreeCosts[ScratchOrder[j]] or DEFAULT_SUBTREE_TICKS) < KeyCost do
			ScratchOrder[j + 1] = ScratchOrder[j]
			j -= 1
		end
		ScratchOrder[j + 1] = Key
	end

	const IdealMean = (TotalCombined / WorkerCount) :: number
	const StickyCeiling = math.max(MaxBandLoad, math.floor(IdealMean * 1.08 + 0.5)) :: number
	const BaseHysteresis = math.floor(IdealMean * 0.12 + 0.5) :: number

	for k = 1, SubtreeCount do
		const SubIdx = ScratchOrder[k] :: number
		const SubCost = math.max(1, SubtreeCosts[SubIdx] or DEFAULT_SUBTREE_TICKS) :: number
		local BestW: number, MinLoad: number = 1, ScratchTotals[1]
		for w = 2, WorkerCount do
			if ScratchTotals[w] < MinLoad then
				MinLoad, BestW = ScratchTotals[w], w
			end
		end
		const PrevOwner = (SubtreeOwners[SubIdx] or 0) :: number
		if PrevOwner >= 1 and PrevOwner <= WorkerCount then
			const PrevLoad = ScratchTotals[PrevOwner] :: number
			const Hysteresis = math.max(SubCost, BaseHysteresis) :: number
			if PrevLoad <= MinLoad + Hysteresis and (PrevLoad + SubCost) <= StickyCeiling then
				BestW = PrevOwner
			end
		end
		ScratchTotals[BestW] += SubCost
		SubtreeOwners[SubIdx] = BestW
		OutMasks[BestW] = bit32.bor(OutMasks[BestW], bit32.lshift(1, SubIdx - 1))
	end
end

--[=[
	Updates empirical per-subtree `Prep` cost estimates and per-worker non-row
	staging overhead from completed worker feedback.

	@param State SlackState -- Scheduler state.
	@param SubtreeMask number? -- Executed `u32` subtree bitmask.
	@param PrepTicks number? -- Elapsed `Prep` duration in `0.1 us` ticks.
	@param WorkerIdx number? -- Optional 1-based worker index.
	@param BandWorkTicks number? -- Optional measured `Stage + Raster` ticks (`0.1 us`).
	@param ExpectedRowTicks number? -- Optional row-attributed band ticks from `RasterInfo`.
]=]
function WorkerSlackHelper.RecordWorkerPrepTiming(
	State: SlackState,
	SubtreeMask: number?,
	PrepTicks: number?,
	WorkerIdx: number?,
	BandWorkTicks: number?,
	ExpectedRowTicks: number?
)
	if WorkerIdx ~= nil and WorkerIdx >= 1 and BandWorkTicks ~= nil and ExpectedRowTicks ~= nil then
		const Extra = math.max(0, BandWorkTicks - ExpectedRowTicks) :: number
		const OldExtra = (State.WorkerExtraTicks[WorkerIdx] or 0) :: number
		State.WorkerExtraTicks[WorkerIdx] = (OldExtra * 2 + Extra + 1) // 3
	end
	if SubtreeMask == nil or SubtreeMask == 0 or PrepTicks == nil or PrepTicks <= 0 then
		return
	end
	const Count = State.SubtreeCount :: number
	local ActiveBits = 0 :: number
	for s = 1, Count do
		if bit32.btest(SubtreeMask, bit32.lshift(1, s - 1)) then
			ActiveBits += 1
		end
	end
	if ActiveBits <= 0 then
		return
	end
	const PerSub = math.max(25, (PrepTicks + ActiveBits // 2) // ActiveBits) :: number
	const Costs = State.SubtreeCosts
	for s = 1, Count do
		if bit32.btest(SubtreeMask, bit32.lshift(1, s - 1)) then
			const OldCost = (Costs[s] or DEFAULT_SUBTREE_TICKS) :: number
			Costs[s] = (OldCost * 3 + PerSub + 2) // 4
		end
	end
end

-- ============================================================================
-- 3. FRAME ORCHESTRATION & POST-SYNC BVH DISPATCH
-- ============================================================================

--[=[
	Updates the authoritative `PrepBvh` in parallel phase, re-syncing topology only
	on structural BVH rebuilds (preserving learned subtree costs and cache affinity
	across moving-entity refits), and computes next-frame worker `SubtreeMasks`.

	@param State SlackState -- Scheduler state.
	@param PrepBvh EntityBvh.EntityBvh -- Authoritative BVH on `RenderPrepWorker`.
	@param Storage EcsTypes.EcsStorageTable -- Scene storage snapshot.
	@param SceneCount number -- Active entity slot ceiling.
	@param Epoch number -- Scene storage epoch.
	@param CamPos vector -- Active camera world position.
	@param RasterInfo RasterInfoBuffer.InfoBuffer -- Empirical row-work history.
	@param BandStarts { number } -- Partitioned worker start rows.
	@param BandEnds { number } -- Partitioned worker end rows.
	@param WorkerCount number -- Active worker count.
	@param ResetDirty boolean? -- Force full BVH re-sync after timeout/reset.
	@return { number } -- Per-worker `u32` subtree bitmasks.
	@return number -- Sync mode (`0` = none, `1` = full `"Sync Bvh"`, `2` = `"Sync Subtrees"`).
]=]
function WorkerSlackHelper.PrepareSlackSchedule(
	State: SlackState,
	PrepBvh: EntityBvh.EntityBvh,
	Storage: EcsTypes.EcsStorageTable,
	SceneCount: number,
	Epoch: number,
	CamPos: vector,
	RasterInfo: RasterInfoBuffer.InfoBuffer,
	BandStarts: { number },
	BandEnds: { number },
	WorkerCount: number,
	ResetDirty: boolean?
): ({ number }, number)
	const Status = EntityBvh.Update(PrepBvh, Storage, SceneCount)
	const Rev = (Storage.MutationRevision or -1) :: number
	const Tree = PrepBvh.Tree
	const NeedTopologySync = (
		ResetDirty == true
		or Status == "Rebuilt"
		or Epoch ~= State.BvhEpoch
		or Tree.NodeCount ~= State.BvhNodeCount
		or Tree.ItemCount ~= State.BvhItemCount
	) :: boolean
	const Delta = (CamPos - State.LastCrackPos) :: vector
	const NeedCrack = (
		NeedTopologySync or State.SubtreeCount <= 0 or vector.dot(Delta, Delta) > RECRACK_DIST_SQ
	) :: boolean

	if NeedCrack then
		State.SubtreeCount = WorkerSlackHelper.CollectSubtrees(Tree, CamPos, State.RootNodes, MAX_SUBTREES)
		State.LastCrackPos = CamPos
		if NeedTopologySync then
			for s = 1, State.SubtreeCount do
				State.SubtreeCosts[s] = DEFAULT_SUBTREE_TICKS
				State.SubtreeOwners[s] = 0
			end
			for w = 1, WorkerCount do
				State.WorkerExtraTicks[w] = 0
			end
		end
	end

	const RootBytes = (State.SubtreeCount * 4) :: number
	if RootBytes > 0 then
		buffer.copy(State.SyncRootsBuf, 0, State.RootNodes, 0, RootBytes)
	end

	local SyncMode = 0 :: number
	if NeedTopologySync then
		State.SyncNodesBuf = CopySliceBucketed(State.SyncNodesBuf, Tree.Nodes, Tree.NodeCount * NODE_STRIDE)
		State.SyncBoundsBuf = CopySliceBucketed(State.SyncBoundsBuf, Tree.Bounds, Tree.ItemCount * BOUNDS_STRIDE)
		State.SyncIdsBuf = CopySliceBucketed(State.SyncIdsBuf, Tree.Ids, Tree.ItemCount * 4)
		State.BvhEpoch, State.BvhRev = Epoch, Rev
		State.BvhNodeCount, State.BvhItemCount = Tree.NodeCount, Tree.ItemCount
		SyncMode = 1
	else
		State.BvhRev = Rev
		if NeedCrack then
			SyncMode = 2
		end
	end

	const BandLoads = State.BandLoads
	const ExtraTicks = State.WorkerExtraTicks
	for w = 1, WorkerCount do
		BandLoads[w] = RasterInfoBuffer.SumBandWork(RasterInfo, BandStarts[w], BandEnds[w])
			+ (if RasterInfo.HasHistory then (ExtraTicks[w] or 0) else 0)
	end
	WorkerSlackHelper.AssignSlackMasks(
		BandLoads, WorkerCount, State.SubtreeCosts, State.SubtreeCount, State.SubtreeOwners, State.WorkerMasks
	)
	return State.WorkerMasks, SyncMode
end

--[=[
	Flushes queued `"Sync Bvh"` or `"Sync Subtrees"` Actor messages after
	`task.synchronize()`.

	@param State SlackState -- Scheduler state.
	@param WorkerActors { Actor } -- Active worker actors.
	@param SyncMode number -- Mode returned by `PrepareSlackSchedule`.
]=]
function WorkerSlackHelper.FlushBvhMessages(State: SlackState, WorkerActors: { Actor }, SyncMode: number)
	if SyncMode == 1 then
		for _, TargetActor: Actor in ipairs(WorkerActors) do
			TargetActor:SendMessage(
				"Sync Bvh",
				State.SyncNodesBuf, State.SyncBoundsBuf, State.SyncIdsBuf,
				State.BvhNodeCount, State.BvhItemCount,
				State.SyncRootsBuf, State.SubtreeCount,
				State.BvhEpoch, State.BvhRev
			)
		end
	elseif SyncMode == 2 then
		for _, TargetActor: Actor in ipairs(WorkerActors) do
			TargetActor:SendMessage("Sync Subtrees", State.SyncRootsBuf, State.SubtreeCount, State.BvhEpoch)
		end
	end
end

return WorkerSlackHelper
