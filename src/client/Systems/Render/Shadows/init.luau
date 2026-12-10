--!strict
--!optimize 2

--[=[
	@class Shadows
	Precomputed time-of-day planar shadow system with strict per-frame bake budgeting,
	day/night lighting sync, and O(1) version-tracked caster invalidation.
]=]

-- Services --
const Lighting = game:GetService("Lighting") :: Lighting
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const ConfigsFolder = SharedFolder:WaitForChild("Configs")
const SharedRenderRoot = SharedFolder:WaitForChild("Systems"):WaitForChild("Render")
const RenderRoot = script.Parent

-- Libraries --
const RenderConfig = require(ConfigsFolder:WaitForChild("RenderConfig"))
const ControllerTheoryConfig = require(ConfigsFolder:WaitForChild("ControllerTheoryConfig"))
const EcsConfigs = require(ConfigsFolder:WaitForChild("EcsConfigs"))
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const EntityBvh = require(SharedRenderRoot:WaitForChild("Culling"):WaitForChild("EntityBvh"))
const VerticeFile =
	require(SharedRenderRoot:WaitForChild("Geometry"):WaitForChild("Vertice"):WaitForChild("VerticeFile"))
const RenderEmitHelper =
	require(RenderRoot:WaitForChild("Geometry"):WaitForChild("RenderStage"):WaitForChild("RenderEmitHelper"))
const StageHelper =
	require(RenderRoot:WaitForChild("Geometry"):WaitForChild("RenderStage"):WaitForChild("RenderEntityStageHelper"))
const ShadowsHullHelper = require(script:WaitForChild("ShadowsHullHelper"))
const PrecomputeHelper = require(script:WaitForChild("ShadowsPrecomputeHelper"))
const ShadowsMath = require(script:WaitForChild("ShadowsMath"))
const ShadowsWorldHelper = require(script:WaitForChild("ShadowsWorldHelper"))

-- Configs --
const ENABLED = true :: boolean
const MAX_CASTERS = RenderConfig.ShadowMaxCasters :: number
const SHADOW_DISTANCE = RenderConfig.ShadowDistance :: number
const MAX_RECOMPUTE_CEILING = math.max(MAX_CASTERS, ControllerTheoryConfig.ControllerMaxShadowRecompute :: number) :: number
const MIN_SUN_HEIGHT = 0.08 :: number
const CASTER_MOVE_REFRESH_SQ = 16 :: number
const CACHE_EVICT_FRAMES = 180 :: number
const SETTINGS_STRIDE = EcsConfigs.SettingsStride :: number
const AMBIENT_LIGHT = RenderConfig.AmbientLight :: number
const DIFFUSE_LIGHT = 1 - AMBIENT_LIGHT :: number

type Entry = PrecomputeHelper.Entry

-- Variables --
local MaxRecomputePerFrame = ControllerTheoryConfig.ControllerMaxShadowRecompute :: number
local CasterRebuildInterval = ControllerTheoryConfig.ControllerFastShadowRebuildInterval :: number
local CasterCount = 0 :: number
local FrameNumber = 0 :: number
local LastRebuildFrame = -1000 :: number
local LastSceneStorage: EcsTypes.EcsStorageTable? = nil
local LastCamX: number, LastCamY: number, LastCamZ: number = math.huge, math.huge, math.huge
local LastShardIdx: number, LastShardCount: number, LastMaxCasters: number = -1, -1, -1
local LastRootMask = -1 :: number
local LastMutationRev = -2 :: number
local CandidateBuf = buffer.create(1024 * 4) :: buffer
local CandidateCap = 1024 :: number

-- Tables --
const Cache: { [number]: Entry } = {}
const CasterList: { number } = table.create(MAX_CASTERS, 0)
const Ctx: ShadowsHullHelper.CasterContext = {
	X = 0, Y = 0, Z = 0, RX = 1, RY = 0, RZ = 0, UX = 0, UY = 1, UZ = 0, FX = 0, FY = 0, FZ = 1,
	HX = 0, HY = 0, HZ = 0, LightX = 0, LightY = 1, LightZ = 0,
	Verts = VerticeFile.ShapeData[0].LocalVertices, VertCount = VerticeFile.ShapeData[0].VertexCount,
}

local Shadows = {
	ProjectWorldPolygons = ShadowsWorldHelper.ProjectPolygons,
}

-- Local Functions --
local function RebuildSingleCaster(
	CullBvh: EntityBvh.EntityBvh, Storage: EcsTypes.EcsStorageTable, Idx: number, BinA: number, BinB: number
): boolean
	if not ShadowsMath.PopulateCasterContext(Ctx, Storage, Idx) then
		Cache[Idx] = nil
		return false
	end
	local E = Cache[Idx]
	if E == nil then
		E = PrecomputeHelper.NewEntry()
		Cache[Idx] = E
	end
	const LX: number, LY: number, LZ: number =
		PrecomputeHelper.ComputeLightForClockTime((BinA - 1) * (24 / PrecomputeHelper.SliceCount))
	Ctx.LightX, Ctx.LightY, Ctx.LightZ = LX, LY, LZ
	PrecomputeHelper.InvalidateEntryBins(E)
	PrecomputeHelper.FindReceivers(E, CullBvh.Tree, Storage, Idx, Ctx)
	PrecomputeHelper.BakeEntryBin(E, BinA, CullBvh.Tree, Storage, Idx, Ctx)
	if BinB ~= BinA then
		PrecomputeHelper.BakeEntryBin(E, BinB, CullBvh.Tree, Storage, Idx, Ctx)
	end
	E.New, E.Seen = false, FrameNumber
	E.IsAabb = (Ctx.RX == 1 and Ctx.UY == 1 and Ctx.FZ == -1 and Ctx.RY == 0 and Ctx.RZ == 0 and Ctx.FX == 0)
	E.LastVersion = if Storage.VersionBuffer ~= nil then buffer.readu32(Storage.VersionBuffer, Idx * 4) else -1
	E.PX, E.PY, E.PZ = Ctx.X, Ctx.Y, Ctx.Z
	E.RX, E.RY, E.RZ, E.UY, E.FX, E.FZ = Ctx.RX, Ctx.RY, Ctx.RZ, Ctx.UY, Ctx.FX, Ctx.FZ
	E.SX, E.SY, E.SZ = Ctx.HX * 2, Ctx.HY * 2, Ctx.HZ * 2
	return true
end

local function PrepareFrameCasters(
	CullBvh: EntityBvh.EntityBvh,
	Storage: EcsTypes.EcsStorageTable,
	Cam: StageHelper.CameraFrame,
	ClockTimeOverride: number?,
	MaxCastersOverride: number?,
	ShardIdx: number?,
	ShardCount: number?,
	RootNodes: buffer?,
	RootCount: number?,
	RootMask: number?
): (boolean, number, number, number, number)
	if not ENABLED or CullBvh.Tree.NodeCount == 0 or (RootMask ~= nil and RootMask == 0) then
		return false, 1, 1, 0, 1
	end
	const LitCam = Cam :: any
	const Sun = LitCam.SunVec :: vector?
	if Sun == nil or Sun.y < MIN_SUN_HEIGHT then
		return false, 1, 1, 0, 1
	end

	RenderEmitHelper.SetLightColors(
		LitCam.AmbR or AMBIENT_LIGHT, LitCam.AmbG or AMBIENT_LIGHT, LitCam.AmbB or AMBIENT_LIGHT,
		LitCam.DirR or DIFFUSE_LIGHT, LitCam.DirG or DIFFUSE_LIGHT, LitCam.DirB or DIFFUSE_LIGHT
	)

	if LastSceneStorage ~= Storage then
		Shadows.Clear()
		LastSceneStorage = Storage
	end
	FrameNumber += 1

	const EffectiveMaxCasters = (if MaxCastersOverride ~= nil
		then math.clamp(MaxCastersOverride, 1, MAX_CASTERS)
		else MAX_CASTERS) :: number
	const ResolvedShardIdx = (ShardIdx or 0) :: number
	const ResolvedShardCount = (ShardCount or 0) :: number
	const CamPos = Cam.Pos
	const MoveDX: number, MoveDY: number, MoveDZ: number =
		CamPos.x - LastCamX, CamPos.y - LastCamY, CamPos.z - LastCamZ
	const ResolvedRootMask = (if RootMask ~= nil then RootMask else -1) :: number
	const CurRev = Storage.MutationRevision :: number?
	const SceneMutated = (CurRev == nil or CurRev ~= LastMutationRev) :: boolean
	const EffectiveInterval = (if RootMask ~= nil then math.max(CasterRebuildInterval, 8) else CasterRebuildInterval) :: number
	const NeedsRefresh = (
		CasterCount == 0
		or (SceneMutated and FrameNumber - LastRebuildFrame >= EffectiveInterval)
		or ResolvedShardIdx ~= LastShardIdx
		or ResolvedShardCount ~= LastShardCount
		or ResolvedRootMask ~= LastRootMask
		or EffectiveMaxCasters ~= LastMaxCasters
		or MoveDX * MoveDX + MoveDY * MoveDY + MoveDZ * MoveDZ > CASTER_MOVE_REFRESH_SQ
	) :: boolean
	if NeedsRefresh then
		const ItemCount = CullBvh.Tree.ItemCount :: number
		if ItemCount > CandidateCap then
			CandidateCap = math.max(ItemCount, CandidateCap * 2)
			CandidateBuf = buffer.create(CandidateCap * 4)
		end
		const Found = EntityBvh.QueryRadius(
			CullBvh, CamPos, SHADOW_DISTANCE, CandidateBuf, CandidateCap,
			ShardIdx, ShardCount, RootNodes, RootCount, RootMask
		) :: number
		CasterCount = ShadowsMath.CollectCastersFromBuffer(
			CandidateBuf, Found, Storage, CamPos, CasterList, EffectiveMaxCasters
		)
		LastRebuildFrame = FrameNumber
		LastCamX, LastCamY, LastCamZ = CamPos.x, CamPos.y, CamPos.z
		LastShardIdx, LastShardCount, LastMaxCasters = ResolvedShardIdx, ResolvedShardCount, EffectiveMaxCasters
		LastRootMask = ResolvedRootMask
		LastMutationRev = if CurRev ~= nil then CurRev else -2
	end

	const ClockTime = (if ClockTimeOverride ~= nil then ClockTimeOverride else Lighting.ClockTime) :: number
	const BinA: number, BinB: number, Alpha: number = PrecomputeHelper.ResolveTimeBins(ClockTime)
	return true, BinA, BinB, Alpha, ShadowsMath.ComputeIllumination(Sun.y)
end

local function ResolveActiveEntry(
	CullBvh: EntityBvh.EntityBvh,
	Storage: EcsTypes.EcsStorageTable,
	Idx: number,
	BinA: number,
	BinB: number,
	Budget: number
): (Entry?, number)
	local E = Cache[Idx]
	if E == nil or ShadowsMath.HasEntryMoved(E, Storage, Idx) then
		if Budget <= 0 then
			return nil, Budget
		end
		if not RebuildSingleCaster(CullBvh, Storage, Idx, BinA, BinB) then
			return nil, Budget - 1
		end
		return Cache[Idx], Budget - 1
	end
	E.Seen = FrameNumber
	if (not E.BinBaked[BinA] or not E.BinBaked[BinB]) and Budget > 0 then
		if not ShadowsMath.PopulateCasterContext(Ctx, Storage, Idx) then
			return nil, Budget - 1
		end
		if not E.BinBaked[BinA] then
			PrecomputeHelper.BakeEntryBin(E, BinA, CullBvh.Tree, Storage, Idx, Ctx)
		end
		if BinB ~= BinA and not E.BinBaked[BinB] then
			PrecomputeHelper.BakeEntryBin(E, BinB, CullBvh.Tree, Storage, Idx, Ctx)
		end
		return E, Budget - 1
	end
	return E, Budget
end

local function SweepStaleCache()
	if FrameNumber % 60 ~= 0 then
		return
	end
	for Key, E in Cache do
		if FrameNumber - E.Seen > CACHE_EVICT_FRAMES then
			Cache[Key] = nil
		end
	end
end

-- Functions --
-- ============================================================================
-- 1. PRECOMPUTE, REBUILD & BUDGET CONTROL
-- ============================================================================

--[=[
	Precomputes ground shadow entries across `[0 .. EntityCount - 1]`.
	@param CullBvh EntityBvh.EntityBvh -- Scene BVH.
	@param Storage EcsTypes.EcsStorageTable -- Source ECS storage.
	@param EntityCount number -- Active entity high-water count.
	@return number -- Number of baked shadow casters.
]=]
function Shadows.Precompute(CullBvh: EntityBvh.EntityBvh, Storage: EcsTypes.EcsStorageTable, EntityCount: number): number
	if LastSceneStorage ~= Storage then
		Shadows.Clear()
		LastSceneStorage = Storage
	end
	const BinA: number, BinB: number = PrecomputeHelper.ResolveTimeBins(Lighting.ClockTime)
	local Count = 0 :: number
	for Idx = 0, EntityCount - 1 do
		if RebuildSingleCaster(CullBvh, Storage, Idx, BinA, BinB) then
			Count += 1
		end
	end
	return Count
end

--[=[
	Rebuilds moved or explicitly specified shadow casters, returning the rebuilt caster count.
	@param CullBvh EntityBvh.EntityBvh -- Scene BVH.
	@param Storage EcsTypes.EcsStorageTable -- Source ECS storage.
	@param MovedEntityIds { number }? -- Optional list of 1-based entity IDs to rebuild.
	@param EntityCount number? -- Optional high-water entity count when scanning all casters.
	@return number -- Rebuilt caster count.
]=]
function Shadows.Rebuild(
	CullBvh: EntityBvh.EntityBvh, Storage: EcsTypes.EcsStorageTable, MovedEntityIds: { number }?, EntityCount: number?
): number
	const BinA: number, BinB: number = PrecomputeHelper.ResolveTimeBins(Lighting.ClockTime)
	local Rebuilt = 0 :: number
	if MovedEntityIds ~= nil then
		for i = 1, #MovedEntityIds do
			const Idx = (MovedEntityIds[i] - 1) :: number
			if Idx >= 0 and RebuildSingleCaster(CullBvh, Storage, Idx, BinA, BinB) then
				Rebuilt += 1
			end
		end
		return Rebuilt
	end

	const Total = (EntityCount or buffer.len(Storage.Settings) // SETTINGS_STRIDE) :: number
	for Idx = 0, Total - 1 do
		const E = Cache[Idx]
		if E ~= nil and not ShadowsMath.HasEntryMoved(E, Storage, Idx) then
			continue
		end
		if RebuildSingleCaster(CullBvh, Storage, Idx, BinA, BinB) then
			Rebuilt += 1
		end
	end
	return Rebuilt
end

--[=[
	Updates per-frame shadow bake budget and visible caster refresh interval.
	@param MaxRecompute number -- Maximum shadow casters rebuilt per frame `[1, MAX_RECOMPUTE_CEILING]`.
	@param RebuildInterval number -- Frame interval between caster list refreshes `[1, 60]`.
]=]
function Shadows.SetQualityBudget(MaxRecompute: number, RebuildInterval: number)
	MaxRecomputePerFrame = math.clamp(math.floor(MaxRecompute), 1, MAX_RECOMPUTE_CEILING)
	CasterRebuildInterval = math.clamp(math.floor(RebuildInterval), 1, 60)
end

--[=[
	Returns `(MaxRecomputePerFrame, CasterRebuildInterval)`.
	@return (number, number) -- Active budget settings.
]=]
function Shadows.GetQualityBudget(): (number, number)
	return MaxRecomputePerFrame, CasterRebuildInterval
end

-- ============================================================================
-- 2. PER-FRAME SHADOW STAGING
-- ============================================================================

--[=[
	Stages contact shadow triangles for nearby casters within `SHADOW_DISTANCE` into `Out`
	with strict per-frame bake budget enforcement and active day/night light color synchronization.
	@param CullBvh EntityBvh.EntityBvh -- Scene BVH.
	@param Storage EcsTypes.EcsStorageTable -- Source ECS storage.
	@param _VisibleCount number -- Legacy visible entity count (unused; casters are queried by 360-degree radius).
	@param Cam StageHelper.CameraFrame -- Active camera frame.
	@param Scratch StageHelper.StageScratch -- Reusable stage scratch buffers.
	@param Out StageHelper.StageOutput -- Target untextured triangle stream.
	@param ClockTimeOverride number? -- Optional clock time in hours.
	@param MaxCastersOverride number? -- Optional caster cap override.
]=]
function Shadows.Stage(
	CullBvh: EntityBvh.EntityBvh, Storage: EcsTypes.EcsStorageTable, _VisibleCount: number,
	Cam: StageHelper.CameraFrame, Scratch: StageHelper.StageScratch, Out: StageHelper.StageOutput,
	ClockTimeOverride: number?, MaxCastersOverride: number?
)
	const Active: boolean, BinA: number, BinB: number, Alpha: number, Illum: number =
		PrepareFrameCasters(CullBvh, Storage, Cam, ClockTimeOverride, MaxCastersOverride)
	if not Active then
		return
	end

	const MaxEntities = (buffer.len(Storage.Settings) // SETTINGS_STRIDE) :: number
	local Budget = MaxRecomputePerFrame :: number
	for I = 1, CasterCount do
		const Idx = CasterList[I] :: number
		if Idx < 0 or Idx >= MaxEntities then
			continue
		end
		const E: Entry?, NextBudget: number = ResolveActiveEntry(CullBvh, Storage, Idx, BinA, BinB, Budget)
		Budget = NextBudget
		if E == nil or (E.BinShaded[BinA] and E.BinShaded[BinB]) then
			continue
		end
		for K = 1, E.SlotCount do
			const S = E.Slots[K]
			const Pts: buffer, Count: number = PrecomputeHelper.ResolveSlotPolygon(S, BinA, BinB, Alpha)
			if Count >= 3 then
				ShadowsMath.EmitShadowPolygon(S, Pts, Count, Cam, Scratch, Out, Illum)
			end
		end
	end
	SweepStaleCache()
end

--[=[
	Bakes and packs world-space shadow polygons for a sharded 360-degree radius around `Cam.Pos`
	into `OutBuf` so `RenderPrepWorker` can project them using the exact current-frame camera and resolution.
	@param CullBvh EntityBvh.EntityBvh -- Scene BVH.
	@param Storage EcsTypes.EcsStorageTable -- Source ECS storage.
	@param Cam StageHelper.CameraFrame -- Reference camera frame for `Pos` and sun/light colors.
	@param OutBuf buffer -- Reusable destination byte buffer (grown on demand).
	@param ClockTimeOverride number? -- Optional clock time in hours.
	@param MaxCastersOverride number? -- Optional per-shard caster cap.
	@param ShardIdx number? -- Optional 1-based shard index.
	@param ShardCount number? -- Optional total shard count.
	@return (buffer, number) -- `(PackedWorldBuf, ByteLength)`.
]=]
function Shadows.CollectWorldPolygons(
	CullBvh: EntityBvh.EntityBvh, Storage: EcsTypes.EcsStorageTable,
	Cam: StageHelper.CameraFrame, OutBuf: buffer,
	ClockTimeOverride: number?, MaxCastersOverride: number?,
	ShardIdx: number?, ShardCount: number?,
	RootNodes: buffer?, RootCount: number?, RootMask: number?
): (buffer, number)
	if RootMask ~= nil and RootMask == 0 then
		return OutBuf, 0
	end
	const Active: boolean, BinA: number, BinB: number, Alpha: number, Illum: number =
		PrepareFrameCasters(
			CullBvh, Storage, Cam, ClockTimeOverride, MaxCastersOverride,
			ShardIdx, ShardCount, RootNodes, RootCount, RootMask
		)
	if not Active then
		return OutBuf, 0
	end

	const MaxEntities = (buffer.len(Storage.Settings) // SETTINGS_STRIDE) :: number
	local DstBuf = OutBuf :: buffer
	local WriteOff = 0 :: number
	local Budget = MaxRecomputePerFrame :: number
	for I = 1, CasterCount do
		const Idx = CasterList[I] :: number
		if Idx < 0 or Idx >= MaxEntities then
			continue
		end
		const E: Entry?, NextBudget: number = ResolveActiveEntry(CullBvh, Storage, Idx, BinA, BinB, Budget)
		Budget = NextBudget
		if E == nil or (E.BinShaded[BinA] and E.BinShaded[BinB]) then
			continue
		end
		for K = 1, E.SlotCount do
			const S = E.Slots[K]
			const Pts: buffer, Count: number = PrecomputeHelper.ResolveSlotPolygon(S, BinA, BinB, Alpha)
			DstBuf, WriteOff = ShadowsWorldHelper.AppendPolygon(DstBuf, WriteOff, S, Pts, Count, Illum)
		end
	end
	SweepStaleCache()
	return DstBuf, WriteOff
end

--[=[
	Clears all cached shadow caster entries.
]=]
function Shadows.Clear()
	table.clear(Cache)
	CasterCount, LastRebuildFrame, LastSceneStorage = 0, -1000, nil
	LastCamX, LastCamY, LastCamZ = math.huge, math.huge, math.huge
	LastShardIdx, LastShardCount, LastMaxCasters = -1, -1, -1
	LastRootMask, LastMutationRev = -1, -2
end

return Shadows
