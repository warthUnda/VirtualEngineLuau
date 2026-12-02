--!strict
--!native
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
const RenderRoot = SharedFolder:WaitForChild("Systems"):WaitForChild("Render")

-- Libraries --
const RenderConfig = require(ConfigsFolder:WaitForChild("RenderConfig"))
const ControllerTheoryConfig = require(ConfigsFolder:WaitForChild("ControllerTheoryConfig"))
const EcsConfigs = require(ConfigsFolder:WaitForChild("EcsConfigs"))
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const EntityBvh = require(RenderRoot:WaitForChild("Culling"):WaitForChild("EntityBvh"))
const VerticeFile = require(RenderRoot:WaitForChild("Geometry"):WaitForChild("Vertice"):WaitForChild("VerticeFile"))
const RenderEmitHelper =
	require(RenderRoot:WaitForChild("Geometry"):WaitForChild("RenderStage"):WaitForChild("RenderEmitHelper"))
const StageHelper =
	require(RenderRoot:WaitForChild("Geometry"):WaitForChild("RenderStage"):WaitForChild("RenderEntityStageHelper"))
const ShadowsHullHelper = require(script:WaitForChild("ShadowsHullHelper"))
const PrecomputeHelper = require(script:WaitForChild("ShadowsPrecomputeHelper"))
const ShadowsMath = require(script:WaitForChild("ShadowsMath"))

-- Configs --
const ENABLED = true :: boolean
const MAX_CASTERS = RenderConfig.ShadowMaxCasters :: number
const MAX_RECOMPUTE_CEILING = math.max(MAX_CASTERS, ControllerTheoryConfig.ControllerMaxShadowRecompute :: number) :: number
const MIN_SUN_HEIGHT = 0.08 :: number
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

-- Tables --
const Cache: { [number]: Entry } = {}
const CasterList: { number } = table.create(MAX_CASTERS, 0)
const Ctx: ShadowsHullHelper.CasterContext = {
	X = 0, Y = 0, Z = 0, RX = 1, RY = 0, RZ = 0, UX = 0, UY = 1, UZ = 0, FX = 0, FY = 0, FZ = 1,
	HX = 0, HY = 0, HZ = 0, LightX = 0, LightY = 1, LightZ = 0,
	Verts = VerticeFile.ShapeData[0].LocalVertices, VertCount = VerticeFile.ShapeData[0].VertexCount,
}

local Shadows = {}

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
	Stages contact shadow triangles for visible nearby casters into `Out` with strict
	per-frame bake budget enforcement and active day/night light color synchronization.
	@param CullBvh EntityBvh.EntityBvh -- Scene BVH with populated `Visible` buffer.
	@param Storage EcsTypes.EcsStorageTable -- Source ECS storage.
	@param VisibleCount number -- Raw visible entity count.
	@param Cam StageHelper.CameraFrame -- Active camera frame.
	@param Scratch StageHelper.StageScratch -- Reusable stage scratch buffers.
	@param Out StageHelper.StageOutput -- Target untextured triangle stream.
	@param ClockTimeOverride number? -- Optional clock time in hours.
]=]
function Shadows.Stage(
	CullBvh: EntityBvh.EntityBvh, Storage: EcsTypes.EcsStorageTable, VisibleCount: number,
	Cam: StageHelper.CameraFrame, Scratch: StageHelper.StageScratch, Out: StageHelper.StageOutput, ClockTimeOverride: number?
)
	if not ENABLED or VisibleCount <= 0 then
		return
	end
	const LitCam = Cam :: any
	const Sun = LitCam.SunVec :: vector?
	if Sun == nil or Sun.y < MIN_SUN_HEIGHT then
		return
	end

	-- Sync active day/night ambient and directional colors so RenderPrepWorker matches worker shading
	RenderEmitHelper.SetLightColors(
		LitCam.AmbR or AMBIENT_LIGHT, LitCam.AmbG or AMBIENT_LIGHT, LitCam.AmbB or AMBIENT_LIGHT,
		LitCam.DirR or DIFFUSE_LIGHT, LitCam.DirG or DIFFUSE_LIGHT, LitCam.DirB or DIFFUSE_LIGHT
	)

	if LastSceneStorage ~= Storage then
		Shadows.Clear()
		LastSceneStorage = Storage
	end
	FrameNumber += 1
	if FrameNumber - LastRebuildFrame >= CasterRebuildInterval then
		LastRebuildFrame = FrameNumber
		CasterCount = ShadowsMath.CollectVisibleCasters(CullBvh, Storage, VisibleCount, Cam.Pos, CasterList, MAX_CASTERS)
	end

	const MaxEntities = (buffer.len(Storage.Settings) // SETTINGS_STRIDE) :: number
	const ClockTime = (if ClockTimeOverride ~= nil then ClockTimeOverride else Lighting.ClockTime) :: number
	const BinA: number, BinB: number, Alpha: number = PrecomputeHelper.ResolveTimeBins(ClockTime)
	const Illum = ShadowsMath.ComputeIllumination(Sun.y)
	local Budget = MaxRecomputePerFrame

	for I = 1, CasterCount do
		const Idx = CasterList[I]
		if Idx < 0 or Idx >= MaxEntities then
			continue
		end
		local E = Cache[Idx]
		if E == nil or ShadowsMath.HasEntryMoved(E, Storage, Idx) then
			if Budget <= 0 then
				continue
			end
			Budget -= 1
			if not RebuildSingleCaster(CullBvh, Storage, Idx, BinA, BinB) then
				continue
			end
			E = Cache[Idx]
		else
			E.Seen = FrameNumber
		end

		if E == nil then
			continue
		end
		if (not E.BinBaked[BinA] or not E.BinBaked[BinB]) and Budget > 0 then
			Budget -= 1
			if not ShadowsMath.PopulateCasterContext(Ctx, Storage, Idx) then
				continue
			end
			if not E.BinBaked[BinA] then
				PrecomputeHelper.BakeEntryBin(E, BinA, CullBvh.Tree, Storage, Idx, Ctx)
			end
			if BinB ~= BinA and not E.BinBaked[BinB] then
				PrecomputeHelper.BakeEntryBin(E, BinB, CullBvh.Tree, Storage, Idx, Ctx)
			end
		end

		if E.BinShaded[BinA] and E.BinShaded[BinB] then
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

	if FrameNumber % 600 ~= 0 then
		return
	end
	for Key, E in Cache do
		if FrameNumber - E.Seen > 600 then
			Cache[Key] = nil
		end
	end
end

--[=[
	Clears all cached shadow caster entries.
]=]
function Shadows.Clear()
	table.clear(Cache)
	CasterCount, LastRebuildFrame, LastSceneStorage = 0, -1000, nil
end

return Shadows
