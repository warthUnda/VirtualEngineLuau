--!strict
--!optimize 2

--[=[
	@class SkyOcclusion
	Concentric-disc BVH raycaster measuring unobstructed sky fraction around a
	target direction with a 2-slot spatial/revision cache.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const ClientFolder = script.Parent
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")

-- Libraries --
const RenderConfig = require(SharedFolder:WaitForChild("Configs"):WaitForChild("RenderConfig"))
const EntityBvh = require(
	SharedFolder:WaitForChild("Systems"):WaitForChild("Render"):WaitForChild("Culling"):WaitForChild("EntityBvh")
)
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const CameraStore = require(
	ClientFolder:WaitForChild("SubSystems"):WaitForChild("Camera"):WaitForChild("CameraStore")
)

-- Configs --
const NEAR_CLIP = RenderConfig.RenderNearClip :: number
const FAR_CLIP = RenderConfig.RenderFarClip :: number
const CACHE_SLOTS = 2 :: number
const TOTAL_OFFSETS = 17 :: number
const ORIGIN_EPS_SQ = 0.0625 :: number
const DIR_DOT_MIN = 0.99985 :: number
const REV_DRIFT_TTL = 0.1 :: number

export type Storage = EcsTypes.EcsStorageTable

export type RendererLike = {
	CullBvh: EntityBvh.EntityBvh?,
	CurrentFrame: number,
}

-- Variables --
local ActiveSampleCount = TOTAL_OFFSETS :: number
local CurrentTree: EntityBvh.EntityBvh? = nil
local CurrentStorage: Storage? = nil
local CurrentEntityCount = 0 :: number
local CurrentCamFrame: any = nil
local CurrentRendererAdvanced = false :: boolean
local LastRendererFrame = -1 :: number
local OwnTree: EntityBvh.EntityBvh? = nil
local NextCacheSlot = 1 :: number

-- Tables --
const OffsetX = {} :: { number }
const OffsetY = {} :: { number }
const CacheTree = table.create(CACHE_SLOTS) :: { EntityBvh.EntityBvh? }
const CacheStorage = table.create(CACHE_SLOTS) :: { Storage? }
const CacheRevision = table.create(CACHE_SLOTS, -2) :: { number }
const CacheClock = table.create(CACHE_SLOTS, -1) :: { number }
const CacheSamples = table.create(CACHE_SLOTS, -1) :: { number }
const CacheRadius = table.create(CACHE_SLOTS, -1) :: { number }
const CacheOrigin = table.create(CACHE_SLOTS, vector.zero) :: { vector }
const CacheDir = table.create(CACHE_SLOTS, vector.zero) :: { vector }
const CacheResult = table.create(CACHE_SLOTS, 1) :: { number }

local SkyOcclusion = {}

-- Local Functions --
local function AddOffset(Radius: number, Angle: number)
	table.insert(OffsetX, Radius * math.cos(Angle))
	table.insert(OffsetY, Radius * math.sin(Angle))
end

AddOffset(0, 0)
for I = 0, 3 do
	AddOffset(0.35, I * math.pi / 2)
end
for I = 0, 5 do
	AddOffset(0.68, I * math.pi / 3 + math.pi / 6)
end
for I = 0, 5 do
	AddOffset(0.95, I * math.pi / 3)
end

-- Functions --
-- ============================================================================
-- 1. SAMPLE BUDGET, SYNC & CLEAR-FRACTION QUERIES
-- ============================================================================

--[=[
	Sets the number of disc rays cast per `GetClearFraction` query (`1..17`).
	@param Count number -- Requested sample count.
]=]
function SkyOcclusion.SetSampleCount(Count: number)
	ActiveSampleCount = math.clamp(math.floor(Count), 1, TOTAL_OFFSETS)
end

--[=[
	Returns the active disc sample count (`1..17`).
	@return number -- Active sample count.
]=]
function SkyOcclusion.GetSampleCount(): number
	return ActiveSampleCount
end

--[=[
	Synchronizes `SkyOcclusion` against `RendererInstance.CullBvh` (or an internal fallback BVH).
	@param RendererInstance RendererLike -- Active renderer or mock state with `CullBvh` and `CurrentFrame`.
	@param Storage Storage -- Active ECS storage table.
	@param EntityCount number -- Active entity high-water count.
]=]
function SkyOcclusion.Update(RendererInstance: RendererLike, Storage: Storage, EntityCount: number)
	CurrentStorage = Storage
	CurrentEntityCount = EntityCount
	CurrentCamFrame = (RendererInstance :: any).CameraFrame
	const RenderedFrame = RendererInstance.CurrentFrame
	CurrentRendererAdvanced = RenderedFrame ~= LastRendererFrame
	LastRendererFrame = RenderedFrame
	CurrentTree = RendererInstance.CullBvh
end

--[=[
	Returns the fraction (`0..1`) of disc rays toward `Direction` unobstructed by world geometry.
	@param Direction Vector3 -- Target sky/light unit direction.
	@param AngularRadius number -- Disc half-angle in radians.
	@return number -- Clear ray fraction in `[0, 1]`.
]=]
function SkyOcclusion.GetClearFraction(Direction: Vector3, AngularRadius: number): number
	const Storage = CurrentStorage
	if Storage == nil then
		return 1
	end

	const Dir = vector.normalize(vector.create(Direction.X, Direction.Y, Direction.Z))
	local Origin: vector
	if CurrentCamFrame ~= nil and CurrentCamFrame.Pos ~= nil then
		Origin = CurrentCamFrame.Pos
	else
		const CamTable = CameraStore.GetCameraTable()
		const CamPos = if CamTable then CamTable.CameraCFrame.Position else Vector3.zero
		Origin = vector.create(CamPos.X, CamPos.Y, CamPos.Z)
	end
	const Samples = math.clamp(ActiveSampleCount, 1, TOTAL_OFFSETS) :: number
	const Rev = if Storage.MutationRevision ~= nil then Storage.MutationRevision else -1 :: number
	const NowClock = os.clock() :: number

	const TargetTree = CurrentTree or OwnTree
	if TargetTree ~= nil then
		for Slot = 1, CACHE_SLOTS do
			if
				CacheTree[Slot] ~= TargetTree
				or CacheStorage[Slot] ~= Storage
				or CacheSamples[Slot] ~= Samples
				or not (math.abs(CacheRadius[Slot] - AngularRadius) < 1e-4)
				or not ((Rev >= 0 and CacheRevision[Slot] == Rev) or (NowClock - CacheClock[Slot]) < REV_DRIFT_TTL)
			then
				continue
			end
			const DeltaO = Origin - CacheOrigin[Slot]
			if vector.dot(DeltaO, DeltaO) < ORIGIN_EPS_SQ and vector.dot(Dir, CacheDir[Slot]) > DIR_DOT_MIN then
				return CacheResult[Slot]
			end
		end
	end

	local Tree = CurrentTree
	if Tree ~= nil then
		if not CurrentRendererAdvanced then
			EntityBvh.Update(Tree, Storage, CurrentEntityCount)
		end
	else
		local Own = OwnTree
		if Own == nil then
			Own = EntityBvh.new(math.max(CurrentEntityCount, 16))
			OwnTree = Own
		end
		EntityBvh.Update(Own :: EntityBvh.EntityBvh, Storage, CurrentEntityCount)
		Tree = Own
	end
	if Tree == nil then
		return 1
	end

	const Helper = if math.abs(Dir.y) < 0.99 then vector.create(0, 1, 0) else vector.create(1, 0, 0)
	const AxisA = vector.normalize(vector.cross(Dir, Helper))
	const AxisB = vector.cross(Dir, AxisA)
	const Spread = math.tan(AngularRadius) :: number

	local Clear = 0 :: number
	for I = 1, Samples do
		const Sample = vector.normalize(Dir + AxisA * (Spread * OffsetX[I]) + AxisB * (Spread * OffsetY[I]))
		if EntityBvh.Raycast(Tree, Storage, Origin, Sample, FAR_CLIP, NEAR_CLIP) == nil then
			Clear += 1
		end
	end

	const Fraction = Clear / Samples :: number
	const TargetSlot = NextCacheSlot :: number
	NextCacheSlot = if TargetSlot >= CACHE_SLOTS then 1 else TargetSlot + 1
	CacheTree[TargetSlot] = Tree
	CacheStorage[TargetSlot] = Storage
	CacheRevision[TargetSlot] = Rev
	CacheClock[TargetSlot] = NowClock
	CacheSamples[TargetSlot] = Samples
	CacheRadius[TargetSlot] = AngularRadius
	CacheOrigin[TargetSlot] = Origin
	CacheDir[TargetSlot] = Dir
	CacheResult[TargetSlot] = Fraction
	return Fraction
end

return SkyOcclusion
