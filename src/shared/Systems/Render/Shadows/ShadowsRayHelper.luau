--!strict
--!native
--!optimize 2

--[=[
	@class ShadowsRayHelper
	Oriented-box slab raycast helpers against `EntityBvh` for planar shadow
	ground-receiver discovery and sun-occluder checks.
]=]

const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const EcsConfigs = require(SharedFolder:WaitForChild("Configs"):WaitForChild("EcsConfigs"))
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const Bvh = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Render"):WaitForChild("Culling"):WaitForChild("Bvh"))

const POSITION_STRIDE = EcsConfigs.PositionStride :: number
const SIZE_STRIDE = EcsConfigs.SizeStride :: number
const DIRECTION_STRIDE = EcsConfigs.DirectionStride :: number
const GROUND_RAY_MAX = 300 :: number
const OCCLUDER_RAY_MAX = 200 :: number
const OCCLUDER_MIN_SIZE = 2 :: number

const RayIn: Bvh.Ray = { Origin = vector.zero, Direction = vector.create(0, -1, 0) }
local RayPos: buffer = buffer.create(0)
local RaySize: buffer = buffer.create(0)
local RayDir: buffer = buffer.create(0)
local RayOX, RayOY, RayOZ = 0, 0, 0
local RayDX, RayDY, RayDZ = 0, -1, 0
local RaySkip = -1
local RayHitIdx = -1
local RayHitDist = math.huge

local ShadowsRayHelper = {}

local function slabAxis(O: number, D: number, H: number, TMin: number, TMax: number): (number, number)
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

local function rayHitsBox(Idx: number, MaxDist: number): number?
	const PosOff, SizeOff, DirOff = Idx * POSITION_STRIDE, Idx * SIZE_STRIDE, Idx * DIRECTION_STRIDE
	const RX, RY, RZ = buffer.readf32(RayDir, DirOff), buffer.readf32(RayDir, DirOff + 4), buffer.readf32(RayDir, DirOff + 8)
	const UX, UY, UZ = buffer.readf32(RayDir, DirOff + 12), buffer.readf32(RayDir, DirOff + 16), buffer.readf32(RayDir, DirOff + 20)
	const FX, FY, FZ = buffer.readf32(RayDir, DirOff + 24), buffer.readf32(RayDir, DirOff + 28), buffer.readf32(RayDir, DirOff + 32)

	const RelX = RayOX - buffer.readf32(RayPos, PosOff)
	const RelY = RayOY - buffer.readf32(RayPos, PosOff + 4)
	const RelZ = RayOZ - buffer.readf32(RayPos, PosOff + 8)

	const OX = RelX * RX + RelY * RY + RelZ * RZ
	const OY = RelX * UX + RelY * UY + RelZ * UZ
	const OZ = RelX * FX + RelY * FY + RelZ * FZ
	const DX = RayDX * RX + RayDY * RY + RayDZ * RZ
	const DY = RayDX * UX + RayDY * UY + RayDZ * UZ
	const DZ = RayDX * FX + RayDY * FY + RayDZ * FZ

	const HX = buffer.readf32(RaySize, SizeOff) * 0.5
	const HY = buffer.readf32(RaySize, SizeOff + 4) * 0.5
	const HZ = buffer.readf32(RaySize, SizeOff + 8) * 0.5

	local TMin, TMax = -math.huge, math.huge
	TMin, TMax = slabAxis(OX, DX, HX, TMin, TMax)
	TMin, TMax = slabAxis(OY, DY, HY, TMin, TMax)
	TMin, TMax = slabAxis(OZ, DZ, HZ, TMin, TMax)

	if TMin > TMax or TMin < 0 or TMin > MaxDist then
		return nil
	end
	return TMin
end

local function visitReceiver(Idx: number, _Enter: number): number?
	if Idx == RaySkip then
		return nil
	end
	const T = rayHitsBox(Idx, GROUND_RAY_MAX)
	if T == nil then
		return nil
	end
	if T <= RayHitDist then
		RayHitDist = T
		RayHitIdx = Idx
	end
	return T
end

local function visitOccluder(Idx: number, _Enter: number): number?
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
	const T = rayHitsBox(Idx, OCCLUDER_RAY_MAX)
	if T ~= nil then
		RayHitIdx = Idx
	end
	return T
end

function ShadowsRayHelper.FindGround(
	Tree: Bvh.Tree,
	Storage: EcsTypes.EcsStorageTable,
	OX: number,
	OY: number,
	OZ: number,
	Skip: number
): (number, number)
	RayPos, RaySize, RayDir = Storage.Position, Storage.Size, Storage.Direction
	RayOX, RayOY, RayOZ = OX, OY, OZ
	RayDX, RayDY, RayDZ = 0, -1, 0
	RaySkip = Skip
	RayHitIdx = -1
	RayHitDist = math.huge
	RayIn.Origin = vector.create(OX, OY, OZ)
	RayIn.Direction = vector.create(0, -1, 0)
	Bvh.Raycast(Tree, RayIn, GROUND_RAY_MAX, visitReceiver)
	return RayHitIdx, RayHitDist
end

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
	RayPos, RaySize, RayDir = Storage.Position, Storage.Size, Storage.Direction
	RayOX, RayOY, RayOZ = CasterX, TopY, CasterZ
	RayDX, RayDY, RayDZ = LightX, LightY, LightZ
	RaySkip = Skip
	RayHitIdx = -1
	RayIn.Origin = vector.create(CasterX, TopY, CasterZ)
	RayIn.Direction = vector.create(LightX, LightY, LightZ)
	Bvh.Raycast(Tree, RayIn, OCCLUDER_RAY_MAX, visitOccluder)
	return RayHitIdx < 0
end

return ShadowsRayHelper
