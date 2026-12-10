--!strict
--!optimize 2

--[=[
	@class ShadowsRayHelper
	Oriented-box slab raycast helpers against `EntityBvh` for planar shadow
	ground-receiver discovery and sun-occluder checks.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")

-- Libraries --
const EcsConfigs = require(SharedFolder:WaitForChild("Configs"):WaitForChild("EcsConfigs"))
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const SettingsComponent = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Ecs"))
const Bvh = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Render"):WaitForChild("Culling"):WaitForChild("Bvh"))

-- Configs --
const POSITION_STRIDE = EcsConfigs.PositionStride :: number
const SIZE_STRIDE = EcsConfigs.SizeStride :: number
const DIRECTION_STRIDE = EcsConfigs.DirectionStride :: number
const SETTINGS_STRIDE = EcsConfigs.SettingsStride :: number
const IS_AABB_MASK = SettingsComponent.IsAabbMask :: number
const SHAPE_ID_BIT_OFFSET = SettingsComponent.ShapeIdBitOffset :: number
const MAX_SHAPE_ID = SettingsComponent.MaxShapeId :: number
const SHAPE_PLANE = 4 :: number
const GROUND_RAY_MAX = 300 :: number
const OCCLUDER_RAY_MAX = 200 :: number
const OCCLUDER_MIN_SIZE = 2 :: number

-- Variables --
local RayPos: buffer = buffer.create(0)
local RaySize: buffer = buffer.create(0)
local RayDir: buffer = buffer.create(0)
local RaySettings: buffer = buffer.create(0)
local RayOX, RayOY, RayOZ = 0, 0, 0
local RayDX, RayDY, RayDZ = 0, -1, 0
local RaySkip = -1
local RayHitIdx = -1
local RayHitDist = math.huge

-- Tables --
const RayIn: Bvh.Ray = { Origin = vector.zero, Direction = vector.create(0, -1, 0) }
local ShadowsRayHelper = {}

-- Local Functions --
local function SlabAxis(O: number, D: number, H: number, TMin: number, TMax: number): (number, number)
	if math.abs(D) < 1e-9 then
		if math.abs(O) > H then
			return math.huge, -math.huge
		end
		return TMin, TMax
	end
	const Inv = 1 / D :: number
	local T1, T2 = (-H - O) * Inv, (H - O) * Inv
	if T1 > T2 then
		T1, T2 = T2, T1
	end
	return math.max(TMin, T1), math.min(TMax, T2)
end

local function RayHitsBox(Idx: number, MaxDist: number): number?
	const PosOff: number, SizeOff: number = Idx * POSITION_STRIDE, Idx * SIZE_STRIDE
	const Settings = buffer.readu32(RaySettings, Idx * SETTINGS_STRIDE) :: number
	const IsPlane = (bit32.band(bit32.rshift(Settings, SHAPE_ID_BIT_OFFSET), MAX_SHAPE_ID) == SHAPE_PLANE) :: boolean
	const RelX = RayOX - buffer.readf32(RayPos, PosOff)
	const RelY = RayOY - buffer.readf32(RayPos, PosOff + 4)
	const RelZ = RayOZ - buffer.readf32(RayPos, PosOff + 8)
	const HX = buffer.readf32(RaySize, SizeOff) * 0.5
	const HY = (if IsPlane then 0.01 else buffer.readf32(RaySize, SizeOff + 4) * 0.5) :: number
	const HZ = buffer.readf32(RaySize, SizeOff + 8) * 0.5

	local TMin, TMax = -math.huge, math.huge
	if bit32.btest(Settings, IS_AABB_MASK) then
		TMin, TMax = SlabAxis(RelX, RayDX, HX, TMin, TMax)
		TMin, TMax = SlabAxis(RelY, RayDY, HY, TMin, TMax)
		TMin, TMax = SlabAxis(RelZ, RayDZ, HZ, TMin, TMax)
	else
		const DirOff = Idx * DIRECTION_STRIDE
		const RX, RY, RZ = buffer.readf32(RayDir, DirOff), buffer.readf32(RayDir, DirOff + 4), buffer.readf32(RayDir, DirOff + 8)
		const UX, UY, UZ = buffer.readf32(RayDir, DirOff + 12), buffer.readf32(RayDir, DirOff + 16), buffer.readf32(RayDir, DirOff + 20)
		const FX, FY, FZ = buffer.readf32(RayDir, DirOff + 24), buffer.readf32(RayDir, DirOff + 28), buffer.readf32(RayDir, DirOff + 32)
		TMin, TMax = SlabAxis(RelX * RX + RelY * RY + RelZ * RZ, RayDX * RX + RayDY * RY + RayDZ * RZ, HX, TMin, TMax)
		TMin, TMax = SlabAxis(RelX * UX + RelY * UY + RelZ * UZ, RayDX * UX + RayDY * UY + RayDZ * UZ, HY, TMin, TMax)
		TMin, TMax = SlabAxis(RelX * FX + RelY * FY + RelZ * FZ, RayDX * FX + RayDY * FY + RayDZ * FZ, HZ, TMin, TMax)
	end

	if TMin > TMax or TMin < 0 or TMin > MaxDist then
		return nil
	end
	return TMin
end

local function VisitReceiver(Idx: number, _Enter: number): number?
	if Idx == RaySkip then
		return nil
	end
	local T: number? = nil
	const Settings = buffer.readu32(RaySettings, Idx * SETTINGS_STRIDE) :: number
	if bit32.btest(Settings, IS_AABB_MASK) then
		const PosOff: number, SizeOff: number = Idx * POSITION_STRIDE, Idx * SIZE_STRIDE
		const HX = buffer.readf32(RaySize, SizeOff) * 0.5
		const HZ = buffer.readf32(RaySize, SizeOff + 8) * 0.5
		if math.abs(RayOX - buffer.readf32(RayPos, PosOff)) > HX or math.abs(RayOZ - buffer.readf32(RayPos, PosOff + 8)) > HZ then
			return nil
		end
		const IsPlane = (bit32.band(bit32.rshift(Settings, SHAPE_ID_BIT_OFFSET), MAX_SHAPE_ID) == SHAPE_PLANE) :: boolean
		const SurfaceY = (if IsPlane
			then buffer.readf32(RayPos, PosOff + 4)
			else buffer.readf32(RayPos, PosOff + 4) + buffer.readf32(RaySize, SizeOff + 4) * 0.5) :: number
		const Dist = RayOY - SurfaceY
		if Dist < 0 or Dist > GROUND_RAY_MAX then
			return nil
		end
		T = Dist
	else
		T = RayHitsBox(Idx, GROUND_RAY_MAX)
		if T == nil then
			return nil
		end
	end
	if (T :: number) <= RayHitDist then
		RayHitDist = T :: number
		RayHitIdx = Idx
	end
	return T
end

local function VisitOccluder(Idx: number, _Enter: number): number?
	if Idx == RaySkip then
		return nil
	end
	const SizeOff = Idx * SIZE_STRIDE
	const Biggest = math.max(
		buffer.readf32(RaySize, SizeOff),
		buffer.readf32(RaySize, SizeOff + 4),
		buffer.readf32(RaySize, SizeOff + 8)
	)
	if Biggest < OCCLUDER_MIN_SIZE then
		return nil
	end
	const T = RayHitsBox(Idx, OCCLUDER_RAY_MAX)
	if T ~= nil then
		RayHitIdx = Idx
	end
	return T
end

-- Functions --
-- ============================================================================
-- 1. BVH SHADOW RAY QUERIES
-- ============================================================================

--[=[
	Finds the closest ground receiver entity directly beneath `(OX, OY, OZ)`.

	@param Tree Bvh.Tree -- Scene BVH tree.
	@param Storage EcsTypes.EcsStorageTable -- Source ECS storage table.
	@param OX number -- Ray origin X.
	@param OY number -- Ray origin Y.
	@param OZ number -- Ray origin Z.
	@param Skip number -- 0-based caster index to ignore.
	@return (number, number) -- `(ReceiverIndex, HitDistance)` (`-1, math.huge` if unhit).
]=]
function ShadowsRayHelper.FindGround(
	Tree: Bvh.Tree,
	Storage: EcsTypes.EcsStorageTable,
	OX: number,
	OY: number,
	OZ: number,
	Skip: number
): (number, number)
	RayPos, RaySize, RayDir, RaySettings = Storage.Position, Storage.Size, Storage.Direction, Storage.Settings
	RayOX, RayOY, RayOZ = OX, OY, OZ
	RayDX, RayDY, RayDZ = 0, -1, 0
	RaySkip = Skip
	RayHitIdx = -1
	RayHitDist = math.huge
	RayIn.Origin = vector.create(OX, OY, OZ)
	RayIn.Direction = vector.create(0, -1, 0)
	Bvh.Raycast(Tree, RayIn, GROUND_RAY_MAX, VisitReceiver)
	return RayHitIdx, RayHitDist
end

--[=[
	Tests whether caster `Skip` has an unobstructed line of sight toward `(LightX, LightY, LightZ)`.

	@param Tree Bvh.Tree -- Scene BVH tree.
	@param Storage EcsTypes.EcsStorageTable -- Source ECS storage table.
	@param Skip number -- 0-based caster index to ignore.
	@param CasterX number -- Caster center X.
	@param TopY number -- Caster top world Y.
	@param CasterZ number -- Caster center Z.
	@param LightX number -- Normalized light X.
	@param LightY number -- Normalized light Y.
	@param LightZ number -- Normalized light Z.
	@return boolean -- True when no occluder blocks the light ray.
]=]
function ShadowsRayHelper.CanSeeSun(
	Tree: Bvh.Tree,
	Storage: EcsTypes.EcsStorageTable,
	Skip: number,
	CasterX: number,
	TopY: number,
	CasterZ: number,
	LightX: number,
	LightY: number,
	LightZ: number
): boolean
	RayPos, RaySize, RayDir, RaySettings = Storage.Position, Storage.Size, Storage.Direction, Storage.Settings
	RayOX, RayOY, RayOZ = CasterX, TopY, CasterZ
	RayDX, RayDY, RayDZ = LightX, LightY, LightZ
	RaySkip = Skip
	RayHitIdx = -1
	RayIn.Origin = vector.create(CasterX, TopY, CasterZ)
	RayIn.Direction = vector.create(LightX, LightY, LightZ)
	Bvh.Raycast(Tree, RayIn, OCCLUDER_RAY_MAX, VisitOccluder)
	return RayHitIdx < 0
end

return ShadowsRayHelper
