--!strict
--!native
--!optimize 2

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Imports --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const ConfigsFolder = SharedFolder:WaitForChild("Configs")
const RenderRoot = SharedFolder:WaitForChild("Systems"):WaitForChild("Render")

const RenderConfig = require(ConfigsFolder:WaitForChild("RenderConfig"))
const EcsConfigs = require(ConfigsFolder:WaitForChild("EcsConfigs"))
const NightConfig =
	require(ReplicatedStorage:WaitForChild("SharedGameplay"):WaitForChild("Configs"):WaitForChild("NightConfig"))
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const Bvh = require(RenderRoot:WaitForChild("Culling"):WaitForChild("Bvh"))
const ShadowsRayHelper = require(script.Parent:WaitForChild("ShadowsRayHelper"))
const ShadowsHullHelper = require(script.Parent:WaitForChild("ShadowsHullHelper"))

-- Settings --
const POSITION_STRIDE = EcsConfigs.PositionStride :: number
const SIZE_STRIDE = EcsConfigs.SizeStride :: number
const DIRECTION_STRIDE = EcsConfigs.DirectionStride :: number
const VISUAL_STRIDE = EcsConfigs.VisualStride :: number
const MAX_RECEIVERS = 4 :: number
const GROUND_RAY_LIFT = 0.25 :: number
const MIN_RECEIVER_UP = 0.85 :: number
const MAX_POLY = ShadowsHullHelper.MaxPoly :: number
const PolyAX = ShadowsHullHelper.PolyAX
const PolyAZ = ShadowsHullHelper.PolyAZ
const SLICE_COUNT = math.max(1, math.floor(NightConfig.ShadowPrecomputeSlices)) :: number
const HOURS_PER_SLICE = (24 / SLICE_COUNT) :: number

export type Slot = {
	PlaneA: number, PlaneBX: number, PlaneBZ: number,
	RA: number, RB: number, ROff: number, HalfX: number,
	FA: number, FB: number, FOff: number, HalfZ: number,
	Idx: number, ColR: number, ColG: number, ColB: number,
	Count: number, Pts: buffer, BinCounts: { number }, BinPts: { buffer },
}

export type Entry = {
	New: boolean, Seen: number, LastVersion: number,
	PX: number, PY: number, PZ: number, RX: number, RY: number, RZ: number,
	UY: number, FX: number, FZ: number, SX: number, SY: number, SZ: number,
	SlotCount: number, Slots: { Slot }, BinBaked: { boolean }, BinShaded: { boolean },
}

-- Variables --
const InterpPtsBuffer = buffer.create(MAX_POLY * 8)

local ShadowsPrecomputeHelper = {
	MaxReceivers = MAX_RECEIVERS,
	SliceCount = SLICE_COUNT,
	InterpPts = InterpPtsBuffer,
}

-- Functions --

local function fillSlot(
	S: Slot,
	Storage: EcsTypes.EcsStorageTable,
	Hit: number,
	HitY: number,
	HitX: number,
	HitZ: number
): boolean
	const GDir, DirOff = Storage.Direction, Hit * DIRECTION_STRIDE
	const NX, NY, NZ = buffer.readf32(GDir, DirOff + 12), buffer.readf32(GDir, DirOff + 16), buffer.readf32(GDir, DirOff + 20)
	if NY < MIN_RECEIVER_UP then
		return false
	end
	const PlaneBX, PlaneBZ = -NX / NY, -NZ / NY
	const PlaneA = HitY - PlaneBX * HitX - PlaneBZ * HitZ
	const GPos, GSize, POff = Storage.Position, Storage.Size, Hit * POSITION_STRIDE
	const GCX, GCY, GCZ = buffer.readf32(GPos, POff), buffer.readf32(GPos, POff + 4), buffer.readf32(GPos, POff + 8)
	const GRX, GRY, GRZ = buffer.readf32(GDir, DirOff), buffer.readf32(GDir, DirOff + 4), buffer.readf32(GDir, DirOff + 8)
	const GFX, GFY, GFZ = buffer.readf32(GDir, DirOff + 24), buffer.readf32(GDir, DirOff + 28), buffer.readf32(GDir, DirOff + 32)

	S.Idx, S.PlaneA, S.PlaneBX, S.PlaneBZ = Hit, PlaneA, PlaneBX, PlaneBZ
	S.RA, S.RB, S.ROff = GRX + GRY * PlaneBX, GRZ + GRY * PlaneBZ, GRY * PlaneA - (GRX * GCX + GRY * GCY + GRZ * GCZ)
	S.FA, S.FB, S.FOff = GFX + GFY * PlaneBX, GFZ + GFY * PlaneBZ, GFY * PlaneA - (GFX * GCX + GFY * GCY + GFZ * GCZ)
	S.HalfX = buffer.readf32(GSize, Hit * SIZE_STRIDE) * 0.5
	S.HalfZ = buffer.readf32(GSize, Hit * SIZE_STRIDE + 8) * 0.5
	const VisOff = Hit * VISUAL_STRIDE
	S.ColR, S.ColG, S.ColB = buffer.readu8(Storage.Visual, VisOff), buffer.readu8(Storage.Visual, VisOff + 1), buffer.readu8(Storage.Visual, VisOff + 2)
	S.Count = 0
	return true
end

local function insideSlot(S: Slot, X: number, Z: number): boolean
	return math.abs(S.RA * X + S.RB * Z + S.ROff) <= S.HalfX and math.abs(S.FA * X + S.FB * Z + S.FOff) <= S.HalfZ
end

--[=[
	Computes the normalized sun/moon light direction `(LX, LY, LZ)` for `ClockTimeHours`.
]=]
function ShadowsPrecomputeHelper.ComputeLightForClockTime(ClockTimeHours: number): (number, number, number)
	if not NightConfig.FollowRealSun or not NightConfig.Enabled then
		const Unit = (RenderConfig.SunDirection :: Vector3).Unit
		return Unit.X, math.max(Unit.Y, NightConfig.SunMinLightHeight), Unit.Z
	end

	const Angle = (((ClockTimeHours % 24) - 6) / 12) * math.pi :: number
	const SunX, SunY, SunZ = math.cos(Angle), math.sin(Angle), -0.35
	if SunY >= 0 then
		const ClampedY = math.max(SunY, NightConfig.SunMinLightHeight) :: number
		const InvLen = 1 / math.sqrt(SunX * SunX + ClampedY * ClampedY + SunZ * SunZ) :: number
		return SunX * InvLen, ClampedY * InvLen, SunZ * InvLen
	end

	const MoonX, MoonY, MoonZ = -SunX, math.max(-SunY, NightConfig.MoonMinLightHeight), -SunZ
	const InvLen = 1 / math.sqrt(MoonX * MoonX + MoonY * MoonY + MoonZ * MoonZ) :: number
	return MoonX * InvLen, MoonY * InvLen, MoonZ * InvLen
end

--[=[
	Resolves adjacent 1-based time-of-day bins `(BinA, BinB, Alpha)` for `ClockTimeHours`.
]=]
function ShadowsPrecomputeHelper.ResolveTimeBins(ClockTimeHours: number): (number, number, number)
	if not NightConfig.FollowRealSun or not NightConfig.Enabled or SLICE_COUNT <= 1 then
		return 1, 1, 0
	end
	const Scaled = (ClockTimeHours % 24) / HOURS_PER_SLICE :: number
	const ZeroBinA = math.floor(Scaled) % SLICE_COUNT :: number
	return ZeroBinA + 1, (ZeroBinA + 1) % SLICE_COUNT + 1, Scaled - math.floor(Scaled)
end

--[=[
	Allocates a reusable shadow caster cache `Entry`.
]=]
function ShadowsPrecomputeHelper.NewEntry(): Entry
	const Slots: { Slot } = table.create(MAX_RECEIVERS)
	for I = 1, MAX_RECEIVERS do
		const BinPts: { buffer } = table.create(SLICE_COUNT)
		for B = 1, SLICE_COUNT do
			BinPts[B] = buffer.create(MAX_POLY * 8)
		end
		Slots[I] = {
			PlaneA = 0, PlaneBX = 0, PlaneBZ = 0, RA = 0, RB = 0, ROff = 0, HalfX = 0,
			FA = 0, FB = 0, FOff = 0, HalfZ = 0, Idx = -1, ColR = 255, ColG = 255, ColB = 255,
			Count = 0, Pts = BinPts[1], BinCounts = table.create(SLICE_COUNT, 0), BinPts = BinPts,
		}
	end
	return {
		New = true, Seen = 0, LastVersion = -1,
		PX = 0, PY = 0, PZ = 0, RX = 0, RY = 0, RZ = 0, UY = 0, FX = 0, FZ = 0, SX = 0, SY = 0, SZ = 0,
		SlotCount = 0, Slots = Slots,
		BinBaked = table.create(SLICE_COUNT, false),
		BinShaded = table.create(SLICE_COUNT, false),
	}
end

--[=[
	Marks all time-of-day bins on `E` dirty so they bake lazily on demand.
]=]
function ShadowsPrecomputeHelper.InvalidateEntryBins(E: Entry)
	for B = 1, SLICE_COUNT do
		E.BinBaked[B], E.BinShaded[B] = false, false
	end
end

--[=[
	Finds up to `MaxReceivers` ground receiver planes beneath caster `Idx`.
]=]
function ShadowsPrecomputeHelper.FindReceivers(
	E: Entry,
	Tree: Bvh.Tree,
	Storage: EcsTypes.EcsStorageTable,
	Idx: number,
	Ctx: ShadowsHullHelper.CasterContext
)
	E.SlotCount = 0
	const Bottom = Ctx.Y - (math.abs(Ctx.RY) * Ctx.HX + math.abs(Ctx.UY) * Ctx.HY + math.abs(Ctx.FY) * Ctx.HZ)
	const OriginY = Bottom + GROUND_RAY_LIFT
	local RefA, RefBX, RefBZ = Bottom, 0, 0
	const Hit, Dist = ShadowsRayHelper.FindGround(Tree, Storage, Ctx.X, OriginY, Ctx.Z, Idx)
	if Hit >= 0 and fillSlot(E.Slots[1], Storage, Hit, OriginY - Dist, Ctx.X, Ctx.Z) then
		E.SlotCount = 1
		RefA, RefBX, RefBZ = E.Slots[1].PlaneA, E.Slots[1].PlaneBX, E.Slots[1].PlaneBZ
	end

	const HullN = ShadowsHullHelper.ProjectHull(Ctx, RefA, RefBX, RefBZ)
	for I = 1, HullN do
		if E.SlotCount >= MAX_RECEIVERS then
			break
		end
		const PX, PZ = PolyAX[I], PolyAZ[I]
		local Covered = false
		for K = 1, E.SlotCount do
			if insideSlot(E.Slots[K], PX, PZ) then
				Covered = true
				break
			end
		end
		if Covered then
			continue
		end
		const H, D = ShadowsRayHelper.FindGround(Tree, Storage, PX, OriginY, PZ, Idx)
		if H < 0 then
			continue
		end
		local Known = false
		for K = 1, E.SlotCount do
			if E.Slots[K].Idx == H then
				Known = true
				break
			end
		end
		if not Known and fillSlot(E.Slots[E.SlotCount + 1], Storage, H, OriginY - D, PX, PZ) then
			E.SlotCount += 1
		end
	end
end

--[=[
	Bakes convex shadow polygons into `BinIdx` for all receiver slots of `E`.
]=]
function ShadowsPrecomputeHelper.BakeEntryBin(
	E: Entry,
	BinIdx: number,
	Tree: Bvh.Tree,
	Storage: EcsTypes.EcsStorageTable,
	Idx: number,
	Ctx: ShadowsHullHelper.CasterContext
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
		end
	else
		for K = 1, E.SlotCount do
			E.Slots[K].BinCounts[BinIdx] = 0
		end
	end
	E.BinBaked[BinIdx] = true
end

--[=[
	Interpolates or selects baked polygon vertices between `BinA` and `BinB`.
]=]
function ShadowsPrecomputeHelper.ResolveSlotPolygon(
	S: Slot,
	BinA: number,
	BinB: number,
	Alpha: number
): (buffer, number)
	const CountA = S.BinCounts[BinA] :: number
	if BinA == BinB or Alpha <= 1e-4 then
		return S.BinPts[BinA], CountA
	end
	const CountB = S.BinCounts[BinB] :: number
	if CountA >= 3 and CountA == CountB then
		const PtsA, PtsB = S.BinPts[BinA], S.BinPts[BinB]
		for I = 0, CountA - 1 do
			const Off = I * 8 :: number
			const AX, AZ = buffer.readf32(PtsA, Off), buffer.readf32(PtsA, Off + 4)
			const BX, BZ = buffer.readf32(PtsB, Off), buffer.readf32(PtsB, Off + 4)
			buffer.writef32(InterpPtsBuffer, Off, AX + (BX - AX) * Alpha)
			buffer.writef32(InterpPtsBuffer, Off + 4, AZ + (BZ - AZ) * Alpha)
		end
		return InterpPtsBuffer, CountA
	end
	if Alpha < 0.5 and CountA >= 3 then
		return S.BinPts[BinA], CountA
	end
	if CountB >= 3 then
		return S.BinPts[BinB], CountB
	end
	return S.BinPts[BinA], CountA
end

return ShadowsPrecomputeHelper
