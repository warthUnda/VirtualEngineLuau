--!strict
--!optimize 2

--[=[
	@class ShadowsPrecomputeHelper
	Time-of-day planar shadow receiver discovery, lazy keyframe bin baking,
	per-bin bounding spheres, and cyclically aligned polygon interpolation.
]=]

-- Services --
const Players = game:GetService("Players") :: Players
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const ConfigsFolder = SharedFolder:WaitForChild("Configs")
const SharedRenderRoot = SharedFolder:WaitForChild("Systems"):WaitForChild("Render")
const ClientGameplay = (Players.LocalPlayer :: Player):WaitForChild("PlayerScripts"):WaitForChild("ClientGameplay")

-- Libraries --
const RenderConfig = require(ConfigsFolder:WaitForChild("RenderConfig"))
const EcsConfigs = require(ConfigsFolder:WaitForChild("EcsConfigs"))
const NightConfig = require(ClientGameplay:WaitForChild("Configs"):WaitForChild("NightConfig"))
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const SettingsComponent = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Ecs"))
const Bvh = require(SharedRenderRoot:WaitForChild("Culling"):WaitForChild("Bvh"))
const ShadowsRayHelper = require(script.Parent:WaitForChild("ShadowsRayHelper"))
const ShadowsHullHelper = require(script.Parent:WaitForChild("ShadowsHullHelper"))

-- Configs --
const POSITION_STRIDE = EcsConfigs.PositionStride :: number
const SIZE_STRIDE = EcsConfigs.SizeStride :: number
const DIRECTION_STRIDE = EcsConfigs.DirectionStride :: number
const VISUAL_STRIDE = EcsConfigs.VisualStride :: number
const SETTINGS_STRIDE = EcsConfigs.SettingsStride :: number
const IS_AABB_MASK = SettingsComponent.IsAabbMask :: number
const MAX_RECEIVERS = RenderConfig.ShadowMaxReceivers :: number
const MIN_RECEIVER_UP = 0.85 :: number
const MAX_SLOT_VERTS = ShadowsHullHelper.MaxSlotVerts :: number
const PolyAX = ShadowsHullHelper.PolyAX
const PolyAZ = ShadowsHullHelper.PolyAZ
const SLICE_COUNT = math.max(1, math.floor(NightConfig.ShadowPrecomputeSlices)) :: number
const HOURS_PER_SLICE = (24 / SLICE_COUNT) :: number

export type Slot = {
	PlaneA: number, PlaneBX: number, PlaneBZ: number,
	RA: number, RB: number, ROff: number, HalfX: number,
	FA: number, FB: number, FOff: number, HalfZ: number,
	Idx: number, ColR: number, ColG: number, ColB: number,
	BoundX: number, BoundY: number, BoundZ: number, BoundRadius: number,
	BinBoundX: { number }, BinBoundY: { number }, BinBoundZ: { number }, BinBoundR: { number },
	Count: number, Pts: buffer, BinCounts: { number }, BinPts: { buffer },
}

export type Entry = {
	New: boolean, IsAabb: boolean?, Seen: number, LastVersion: number,
	PX: number, PY: number, PZ: number, RX: number, RY: number, RZ: number,
	UY: number, FX: number, FZ: number, SX: number, SY: number, SZ: number,
	SlotCount: number, Slots: { Slot }, BinBaked: { boolean }, BinShaded: { boolean },
}

-- Buffers
const InterpPtsBuffer = buffer.create(MAX_SLOT_VERTS * 8)

-- Tables --
local ShadowsPrecomputeHelper = {
	MaxReceivers = MAX_RECEIVERS,
	SliceCount = SLICE_COUNT,
	InterpPts = InterpPtsBuffer,
}

-- Local Functions --
local function FillSlot(
	S: Slot, Storage: EcsTypes.EcsStorageTable, Hit: number, HitY: number, HitX: number, HitZ: number
): boolean
	const GPos: buffer, GSize: buffer, POff: number = Storage.Position, Storage.Size, Hit * POSITION_STRIDE
	const GCX: number, GCZ: number = buffer.readf32(GPos, POff), buffer.readf32(GPos, POff + 8)
	if bit32.btest(buffer.readu32(Storage.Settings, Hit * SETTINGS_STRIDE), IS_AABB_MASK) then
		S.Idx, S.PlaneA, S.PlaneBX, S.PlaneBZ = Hit, HitY, 0, 0
		S.RA, S.RB, S.ROff = 1, 0, -GCX
		S.FA, S.FB, S.FOff = 0, -1, GCZ
	else
		const GDir: buffer, DirOff: number = Storage.Direction, Hit * DIRECTION_STRIDE
		const NX: number, NY: number, NZ: number =
			buffer.readf32(GDir, DirOff + 12), buffer.readf32(GDir, DirOff + 16), buffer.readf32(GDir, DirOff + 20)
		if NY < MIN_RECEIVER_UP then
			return false
		end
		const PlaneBX: number, PlaneBZ: number = -NX / NY, -NZ / NY
		const PlaneA = HitY - PlaneBX * HitX - PlaneBZ * HitZ
		const GCY = buffer.readf32(GPos, POff + 4)
		const GRX: number, GRY: number, GRZ: number =
			buffer.readf32(GDir, DirOff), buffer.readf32(GDir, DirOff + 4), buffer.readf32(GDir, DirOff + 8)
		const GFX: number, GFY: number, GFZ: number =
			buffer.readf32(GDir, DirOff + 24), buffer.readf32(GDir, DirOff + 28), buffer.readf32(GDir, DirOff + 32)
		S.Idx, S.PlaneA, S.PlaneBX, S.PlaneBZ = Hit, PlaneA, PlaneBX, PlaneBZ
		S.RA, S.RB, S.ROff = GRX + GRY * PlaneBX, GRZ + GRY * PlaneBZ, GRY * PlaneA - (GRX * GCX + GRY * GCY + GRZ * GCZ)
		S.FA, S.FB, S.FOff = GFX + GFY * PlaneBX, GFZ + GFY * PlaneBZ, GFY * PlaneA - (GFX * GCX + GFY * GCY + GFZ * GCZ)
	end
	S.HalfX = buffer.readf32(GSize, Hit * SIZE_STRIDE) * 0.5
	S.HalfZ = buffer.readf32(GSize, Hit * SIZE_STRIDE + 8) * 0.5
	const VisOff = Hit * VISUAL_STRIDE
	S.ColR, S.ColG, S.ColB =
		buffer.readu8(Storage.Visual, VisOff), buffer.readu8(Storage.Visual, VisOff + 1), buffer.readu8(Storage.Visual, VisOff + 2)
	S.Count, S.BoundRadius = 0, 0
	return true
end

local function InsideSlot(S: Slot, X: number, Z: number): boolean
	return math.abs(S.RA * X + S.RB * Z + S.ROff) <= S.HalfX and math.abs(S.FA * X + S.FB * Z + S.FOff) <= S.HalfZ
end

local function ProbeReceiverAt(
	E: Entry, Tree: Bvh.Tree, Storage: EcsTypes.EcsStorageTable, Idx: number, PX: number, OriginY: number, PZ: number
)
	if E.SlotCount >= MAX_RECEIVERS then
		return
	end
	for K = 1, E.SlotCount do
		if InsideSlot(E.Slots[K], PX, PZ) then
			return
		end
	end
	const Hit: number, Dist: number = ShadowsRayHelper.FindGround(Tree, Storage, PX, OriginY, PZ, Idx)
	if Hit < 0 then
		return
	end
	for K = 1, E.SlotCount do
		if E.Slots[K].Idx == Hit then
			return
		end
	end
	const NextSlotIdx = E.SlotCount + 1 :: number
	local TargetSlot = E.Slots[NextSlotIdx]
	if TargetSlot == nil then
		TargetSlot = ShadowsPrecomputeHelper.NewSlot()
		E.Slots[NextSlotIdx] = TargetSlot
	end
	if FillSlot(TargetSlot, Storage, Hit, OriginY - Dist, PX, PZ) then
		E.SlotCount = NextSlotIdx
	end
end

local function SelectBinBounds(S: Slot, BinIdx: number)
	S.BoundX, S.BoundY, S.BoundZ, S.BoundRadius =
		S.BinBoundX[BinIdx], S.BinBoundY[BinIdx], S.BinBoundZ[BinIdx], S.BinBoundR[BinIdx]
end

-- Functions --
-- ============================================================================
-- 1. TIME-OF-DAY LIGHT & BIN RESOLUTION
-- ============================================================================

--[=[
	Computes the normalized sun/moon light direction `(LX, LY, LZ)` for `ClockTimeHours`.
	@param ClockTimeHours number -- Time of day in `[0, 24)` hours.
	@return (number, number, number) -- Normalized light vector `(LX, LY, LZ)`.
]=]
function ShadowsPrecomputeHelper.ComputeLightForClockTime(ClockTimeHours: number): (number, number, number)
	if not NightConfig.FollowRealSun or not NightConfig.Enabled then
		const Unit = (RenderConfig.SunDirection :: Vector3).Unit
		return Unit.X, math.max(Unit.Y, NightConfig.SunMinLightHeight), Unit.Z
	end

	const Angle = ((((ClockTimeHours % 24) - 6) / 12) * math.pi) :: number
	const SunX: number, SunY: number, SunZ: number = math.cos(Angle), math.sin(Angle), -0.35
	if SunY >= 0 then
		const ClampedY = math.max(SunY, NightConfig.SunMinLightHeight) :: number
		const InvLen = (1 / math.sqrt(SunX * SunX + ClampedY * ClampedY + SunZ * SunZ)) :: number
		return SunX * InvLen, ClampedY * InvLen, SunZ * InvLen
	end

	const MoonX: number, MoonY: number, MoonZ: number = -SunX, math.max(-SunY, NightConfig.MoonMinLightHeight), -SunZ
	const InvLen = (1 / math.sqrt(MoonX * MoonX + MoonY * MoonY + MoonZ * MoonZ)) :: number
	return MoonX * InvLen, MoonY * InvLen, MoonZ * InvLen
end

--[=[
	Resolves adjacent 1-based time-of-day bins `(BinA, BinB, Alpha)` for `ClockTimeHours`.
	@param ClockTimeHours number -- Time of day in `[0, 24)` hours.
	@return (number, number, number) -- `(BinA, BinB, Alpha)`.
]=]
function ShadowsPrecomputeHelper.ResolveTimeBins(ClockTimeHours: number): (number, number, number)
	if not NightConfig.FollowRealSun or not NightConfig.Enabled or SLICE_COUNT <= 1 then
		return 1, 1, 0
	end
	const Scaled = ((ClockTimeHours % 24) / HOURS_PER_SLICE) :: number
	const ZeroBinA = (math.floor(Scaled) % SLICE_COUNT) :: number
	return ZeroBinA + 1, (ZeroBinA + 1) % SLICE_COUNT + 1, Scaled - math.floor(Scaled)
end

-- ============================================================================
-- 2. ENTRY ALLOCATION, RECEIVER DISCOVERY & BIN BAKING
-- ============================================================================

--[=[
	Allocates a reusable shadow caster cache `Entry`.
	@return Entry -- Preallocated shadow entry.
]=]
const LazyBinPtsMeta = {
	__index = function(Self: { [number]: buffer }, BinIdx: number): buffer
		const Buf = buffer.create(MAX_SLOT_VERTS * 8)
		rawset(Self, BinIdx, Buf)
		return Buf
	end,
}

function ShadowsPrecomputeHelper.NewSlot(): Slot
	const BinPts = setmetatable({}, LazyBinPtsMeta) :: any
	const FirstPts = buffer.create(MAX_SLOT_VERTS * 8)
	rawset(BinPts, 1, FirstPts)
	return {
		PlaneA = 0, PlaneBX = 0, PlaneBZ = 0, RA = 0, RB = 0, ROff = 0, HalfX = 0,
		FA = 0, FB = 0, FOff = 0, HalfZ = 0, Idx = -1, ColR = 255, ColG = 255, ColB = 255,
		BoundX = 0, BoundY = 0, BoundZ = 0, BoundRadius = 0,
		BinBoundX = table.create(SLICE_COUNT, 0), BinBoundY = table.create(SLICE_COUNT, 0),
		BinBoundZ = table.create(SLICE_COUNT, 0), BinBoundR = table.create(SLICE_COUNT, 0),
		Count = 0, Pts = FirstPts, BinCounts = table.create(SLICE_COUNT, 0), BinPts = BinPts,
	}
end

function ShadowsPrecomputeHelper.NewEntry(): Entry
	const Slots: { Slot } = table.create(1)
	Slots[1] = ShadowsPrecomputeHelper.NewSlot()
	return {
		New = true, IsAabb = true, Seen = 0, LastVersion = -1,
		PX = 0, PY = 0, PZ = 0, RX = 0, RY = 0, RZ = 0, UY = 0, FX = 0, FZ = 0, SX = 0, SY = 0, SZ = 0,
		SlotCount = 0, Slots = Slots,
		BinBaked = table.create(SLICE_COUNT, false),
		BinShaded = table.create(SLICE_COUNT, false),
	}
end

--[=[
	Marks all time-of-day bins on `E` dirty so they bake lazily on demand.
	@param E Entry -- Target shadow entry.
]=]
function ShadowsPrecomputeHelper.InvalidateEntryBins(E: Entry)
	for B = 1, SLICE_COUNT do
		E.BinBaked[B], E.BinShaded[B] = false, false
	end
end

--[=[
	Finds up to `MaxReceivers` ground receiver planes beneath caster `Idx`, probing
	hull corners and midpoints so narrow intermediate strips are discovered cleanly.
	@param E Entry -- Target shadow entry.
	@param Tree Bvh.Tree -- Scene BVH tree.
	@param Storage EcsTypes.EcsStorageTable -- Source ECS storage table.
	@param Idx number -- 0-based caster entity index.
	@param Ctx ShadowsHullHelper.CasterContext -- Populated caster context.
]=]
function ShadowsPrecomputeHelper.FindReceivers(
	E: Entry, Tree: Bvh.Tree, Storage: EcsTypes.EcsStorageTable, Idx: number, Ctx: ShadowsHullHelper.CasterContext
)
	E.SlotCount = 0
	const HalfExtentY = math.abs(Ctx.RY) * Ctx.HX + math.abs(Ctx.UY) * Ctx.HY + math.abs(Ctx.FY) * Ctx.HZ
	const Bottom = Ctx.Y - HalfExtentY
	const OriginY = Ctx.Y :: number
	local RefA: number, RefBX: number, RefBZ: number = Bottom, 0, 0
	const Hit: number, Dist: number = ShadowsRayHelper.FindGround(Tree, Storage, Ctx.X, OriginY, Ctx.Z, Idx)
	if Hit >= 0 and FillSlot(E.Slots[1], Storage, Hit, OriginY - Dist, Ctx.X, Ctx.Z) then
		E.SlotCount = 1
		RefA, RefBX, RefBZ = E.Slots[1].PlaneA, E.Slots[1].PlaneBX, E.Slots[1].PlaneBZ
	end

	const HullN = ShadowsHullHelper.ProjectHull(Ctx, RefA, RefBX, RefBZ)
	for I = 1, HullN do
		if E.SlotCount >= MAX_RECEIVERS then
			break
		end
		const PX: number, PZ: number = PolyAX[I], PolyAZ[I]
		ProbeReceiverAt(E, Tree, Storage, Idx, PX, OriginY, PZ)
		if E.SlotCount < MAX_RECEIVERS then
			ProbeReceiverAt(E, Tree, Storage, Idx, (Ctx.X + PX) * 0.5, OriginY, (Ctx.Z + PZ) * 0.5)
		end
	end
end

--[=[
	Bakes convex shadow polygons and per-bin bounding spheres into `BinIdx` for all receiver slots of `E`.
	@param E Entry -- Target shadow entry.
	@param BinIdx number -- 1-based time-of-day bin index.
	@param Tree Bvh.Tree -- Scene BVH tree.
	@param Storage EcsTypes.EcsStorageTable -- Source ECS storage table.
	@param Idx number -- 0-based caster entity index.
	@param Ctx ShadowsHullHelper.CasterContext -- Populated caster context.
]=]
function ShadowsPrecomputeHelper.BakeEntryBin(
	E: Entry, BinIdx: number, Tree: Bvh.Tree, Storage: EcsTypes.EcsStorageTable, Idx: number, Ctx: ShadowsHullHelper.CasterContext
)
	const LX: number, LY: number, LZ: number =
		ShadowsPrecomputeHelper.ComputeLightForClockTime((BinIdx - 1) * HOURS_PER_SLICE)
	Ctx.LightX, Ctx.LightY, Ctx.LightZ = LX, LY, LZ

	const TopY = Ctx.Y + math.abs(Ctx.RY) * Ctx.HX + math.abs(Ctx.UY) * Ctx.HY + math.abs(Ctx.FY) * Ctx.HZ
	const Shaded = not ShadowsRayHelper.CanSeeSun(Tree, Storage, Idx, Ctx.X, TopY, Ctx.Z, LX, LY, LZ)
	E.BinShaded[BinIdx] = Shaded
	if not Shaded then
		for K = 1, E.SlotCount do
			const S = E.Slots[K]
			S.Pts = S.BinPts[BinIdx]
			ShadowsHullHelper.BuildSlotPolygon(S, Ctx)
			S.BinCounts[BinIdx] = S.Count
			S.BinBoundX[BinIdx], S.BinBoundY[BinIdx], S.BinBoundZ[BinIdx], S.BinBoundR[BinIdx] =
				S.BoundX, S.BoundY, S.BoundZ, S.BoundRadius
		end
	else
		for K = 1, E.SlotCount do
			const S = E.Slots[K]
			S.BinCounts[BinIdx], S.BinBoundR[BinIdx] = 0, 0
		end
	end
	E.BinBaked[BinIdx] = true
end

--[=[
	Cyclically aligns and interpolates baked polygon vertices between `BinA` and `BinB`,
	preventing bowtie inversions when the convex-hull starting index shifts between bins.
	@param S Slot -- Receiver slot descriptor.
	@param BinA number -- Primary 1-based time-of-day bin.
	@param BinB number -- Secondary 1-based time-of-day bin.
	@param Alpha number -- Blend factor `[0, 1]` from `BinA` to `BinB`.
	@return (buffer, number) -- Active `(PtsBuffer, VertexCount)`.
]=]
function ShadowsPrecomputeHelper.ResolveSlotPolygon(
	S: Slot, BinA: number, BinB: number, Alpha: number
): (buffer, number)
	const CountA = S.BinCounts[BinA] :: number
	if BinA == BinB or Alpha <= 1e-4 then
		SelectBinBounds(S, BinA)
		return S.BinPts[BinA], CountA
	end
	const CountB = S.BinCounts[BinB] :: number
	if CountA >= 3 and CountA == CountB then
		const PtsA: buffer, PtsB: buffer = S.BinPts[BinA], S.BinPts[BinB]
		local BestShift: number, BestDist: number = 0, math.huge
		for Shift = 0, CountA - 1 do
			local SumDist = 0 :: number
			for I = 0, CountA - 1 do
				const AOff: number, BOff: number = I * 8, ((I + Shift) % CountA) * 8
				const DX = buffer.readf32(PtsA, AOff) - buffer.readf32(PtsB, BOff)
				const DZ = buffer.readf32(PtsA, AOff + 4) - buffer.readf32(PtsB, BOff + 4)
				SumDist += DX * DX + DZ * DZ
			end
			if SumDist < BestDist then
				BestDist, BestShift = SumDist, Shift
			end
		end

		for I = 0, CountA - 1 do
			const AOff: number, BOff: number = I * 8, ((I + BestShift) % CountA) * 8
			const AX: number, AZ: number = buffer.readf32(PtsA, AOff), buffer.readf32(PtsA, AOff + 4)
			const BX: number, BZ: number = buffer.readf32(PtsB, BOff), buffer.readf32(PtsB, BOff + 4)
			buffer.writef32(InterpPtsBuffer, AOff, AX + (BX - AX) * Alpha)
			buffer.writef32(InterpPtsBuffer, AOff + 4, AZ + (BZ - AZ) * Alpha)
		end

		local SignedArea2 = 0 :: number
		for I = 0, CountA - 1 do
			const O0: number, O1: number = I * 8, ((I + 1) % CountA) * 8
			SignedArea2 += buffer.readf32(InterpPtsBuffer, O0) * buffer.readf32(InterpPtsBuffer, O1 + 4)
				- buffer.readf32(InterpPtsBuffer, O1) * buffer.readf32(InterpPtsBuffer, O0 + 4)
		end
		if math.abs(SignedArea2) > 1e-3 then
			const BAX: number, BAY: number, BAZ: number, BAR: number =
				S.BinBoundX[BinA], S.BinBoundY[BinA], S.BinBoundZ[BinA], S.BinBoundR[BinA]
			const BBX: number, BBY: number, BBZ: number, BBR: number =
				S.BinBoundX[BinB], S.BinBoundY[BinB], S.BinBoundZ[BinB], S.BinBoundR[BinB]
			S.BoundX, S.BoundY, S.BoundZ = BAX + (BBX - BAX) * Alpha, BAY + (BBY - BAY) * Alpha, BAZ + (BBZ - BAZ) * Alpha
			S.BoundRadius = math.max(BAR, BBR)
			return InterpPtsBuffer, CountA
		end
	end

	const PickBin = if (Alpha < 0.5 and CountA >= 3) or CountB < 3 then BinA else BinB
	SelectBinBounds(S, PickBin)
	return S.BinPts[PickBin], if PickBin == BinA then CountA else CountB
end

return ShadowsPrecomputeHelper
