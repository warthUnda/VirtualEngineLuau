--!strict
--!native
--!optimize 2

--[=[
	@class ShadowsHullHelper
	2D convex-hull projection, deduplicated Sutherland-Hodgman receiver-rectangle
	clipping, curved-hull vertex simplification, and per-slot bounding-sphere
	computation for planar shadow generation.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Libraries --
const RenderConfig =
	require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Configs"):WaitForChild("RenderConfig"))

-- Configs --
const SHADOW_SUN_HEIGHT_FLOOR = 0.15 :: number
const MAX_SHADOW_T = RenderConfig.ShadowMaxCastDistance :: number
const MAX_POLY = 64 :: number
const MAX_HULL = MAX_POLY - 4 :: number
const MAX_SLOT_VERTS = 10 :: number
const MAX_SRC_VERTS = 256 :: number
const MIN_VERT_DIST_SQ = 1e-4 :: number
const MIN_COLLINEAR_AREA = 0.02 :: number

export type CasterContext = {
	X: number, Y: number, Z: number,
	RX: number, RY: number, RZ: number,
	UX: number, UY: number, UZ: number,
	FX: number, FY: number, FZ: number,
	HX: number, HY: number, HZ: number,
	LightX: number, LightY: number, LightZ: number,
	Verts: { vector },
	VertCount: number,
	IsAabbCube: boolean?,
}

-- Tables --
const SrcX: { number } = table.create(MAX_SRC_VERTS, 0)
const SrcZ: { number } = table.create(MAX_SRC_VERTS, 0)
const Order: { number } = table.create(MAX_SRC_VERTS, 0)
const HullIdx: { number } = table.create(MAX_SRC_VERTS * 2 + 2, 0)
const PolyAX: { number } = table.create(MAX_POLY, 0)
const PolyAZ: { number } = table.create(MAX_POLY, 0)
const PolyBX: { number } = table.create(MAX_POLY, 0)
const PolyBZ: { number } = table.create(MAX_POLY, 0)

local ShadowsHullHelper = {
	MaxPoly = MAX_POLY,
	MaxSlotVerts = MAX_SLOT_VERTS,
	PolyAX = PolyAX,
	PolyAZ = PolyAZ,
}

-- Local Functions --
local function ConvexHull(N: number): number
	for I = 1, N do
		Order[I] = I
	end
	for I = 2, N do
		const K = Order[I]
		const KX: number, KZ: number = SrcX[K], SrcZ[K]
		local J = I - 1
		while J >= 1 do
			const O = Order[J]
			if SrcX[O] > KX or (SrcX[O] == KX and SrcZ[O] > KZ) then
				Order[J + 1] = O
				J -= 1
			else
				break
			end
		end
		Order[J + 1] = K
	end

	local Count = 0
	for I = 1, N do
		const K = Order[I]
		while Count >= 2 do
			const A: number, B: number = HullIdx[Count - 1], HullIdx[Count]
			if (SrcX[B] - SrcX[A]) * (SrcZ[K] - SrcZ[A]) - (SrcZ[B] - SrcZ[A]) * (SrcX[K] - SrcX[A]) <= 0 then
				Count -= 1
			else
				break
			end
		end
		Count += 1
		HullIdx[Count] = K
	end

	const Lower = Count + 1
	for I = N - 1, 1, -1 do
		const K = Order[I]
		while Count >= Lower do
			const A: number, B: number = HullIdx[Count - 1], HullIdx[Count]
			if (SrcX[B] - SrcX[A]) * (SrcZ[K] - SrcZ[A]) - (SrcZ[B] - SrcZ[A]) * (SrcX[K] - SrcX[A]) <= 0 then
				Count -= 1
			else
				break
			end
		end
		Count += 1
		HullIdx[Count] = K
	end
	return Count - 1
end

local function ClipHalfPlane(
	InX: { number }, InZ: { number }, N: number,
	OutX: { number }, OutZ: { number },
	A: number, B: number, D: number
): number
	local Count = 0
	local PrevX: number, PrevZ: number = InX[N], InZ[N]
	local PrevD = A * PrevX + B * PrevZ - D
	for I = 1, N do
		const CurX: number, CurZ: number = InX[I], InZ[I]
		const CurD = A * CurX + B * CurZ - D
		if CurD <= 0 then
			if PrevD > 0 and CurD < 0 then
				const T = PrevD / (PrevD - CurD)
				Count += 1
				OutX[Count], OutZ[Count] = PrevX + (CurX - PrevX) * T, PrevZ + (CurZ - PrevZ) * T
			end
			Count += 1
			OutX[Count], OutZ[Count] = CurX, CurZ
		elseif PrevD < 0 then
			const T = PrevD / (PrevD - CurD)
			Count += 1
			OutX[Count], OutZ[Count] = PrevX + (CurX - PrevX) * T, PrevZ + (CurZ - PrevZ) * T
		end
		PrevX, PrevZ, PrevD = CurX, CurZ, CurD
	end
	return Count
end

local function DeduplicateAndSimplify(XArr: { number }, ZArr: { number }, InCount: number): number
	local Count = 0 :: number
	for I = 1, InCount do
		const CX: number, CZ: number = XArr[I], ZArr[I]
		if Count > 0 then
			const DX: number, DZ: number = CX - XArr[Count], CZ - ZArr[Count]
			if DX * DX + DZ * DZ < MIN_VERT_DIST_SQ then
				continue
			end
		end
		Count += 1
		XArr[Count], ZArr[Count] = CX, CZ
	end
	while Count > 2 do
		const DX: number, DZ: number = XArr[Count] - XArr[1], ZArr[Count] - ZArr[1]
		if DX * DX + DZ * DZ >= MIN_VERT_DIST_SQ then
			break
		end
		Count -= 1
	end
	if Count < 3 then
		return 0
	end

	-- Iteratively drop the smallest-area rim vertex while over MAX_SLOT_VERTS or nearly collinear
	while Count > 3 do
		local MinArea: number, DropIdx: number = math.huge, -1
		for I = 1, Count do
			const PrevIdx = (if I == 1 then Count else I - 1) :: number
			const NextIdx = (if I == Count then 1 else I + 1) :: number
			const Area2 = math.abs(
				(XArr[I] - XArr[PrevIdx]) * (ZArr[NextIdx] - ZArr[PrevIdx])
					- (ZArr[I] - ZArr[PrevIdx]) * (XArr[NextIdx] - XArr[PrevIdx])
			) :: number
			if Area2 < MinArea then
				MinArea, DropIdx = Area2, I
			end
		end
		if Count <= MAX_SLOT_VERTS and MinArea >= MIN_COLLINEAR_AREA then
			break
		end
		for J = DropIdx, Count - 1 do
			XArr[J], ZArr[J] = XArr[J + 1], ZArr[J + 1]
		end
		Count -= 1
	end
	return Count
end

-- Functions --
-- ============================================================================
-- 1. HULL PROJECTION & SLOT POLYGON GENERATION
-- ============================================================================

--[=[
	Projects caster vertices along `Ctx.Light` onto `(PlaneA, PlaneBX, PlaneBZ)` and computes
	the 2D convex hull in CW `(X, Z)` order (upward-facing winding).
	@param Ctx CasterContext -- Populated caster transform, shape vertices, and light direction.
	@param PlaneA number -- Receiver plane intercept `Y0 - BX*X0 - BZ*Z0`.
	@param PlaneBX number -- Receiver plane X slope.
	@param PlaneBZ number -- Receiver plane Z slope.
	@return number -- Number of hull vertices written into `PolyAX`/`PolyAZ`.
]=]
function ShadowsHullHelper.ProjectHull(Ctx: CasterContext, PlaneA: number, PlaneBX: number, PlaneBZ: number): number
	const LyEff = math.max(Ctx.LightY - PlaneBX * Ctx.LightX - PlaneBZ * Ctx.LightZ, SHADOW_SUN_HEIGHT_FLOOR)
	const CX: number, CY: number, CZ: number = Ctx.X, Ctx.Y, Ctx.Z
	const LX: number, LZ: number = Ctx.LightX, Ctx.LightZ
	if Ctx.IsAabbCube == true and PlaneBX == 0 and PlaneBZ == 0 then
		const TBot = math.clamp((CY - Ctx.HY - PlaneA) / LyEff, 0, MAX_SHADOW_T) :: number
		const TTop = math.clamp((CY + Ctx.HY - PlaneA) / LyEff, 0, MAX_SHADOW_T) :: number
		const BX0, BX1 = CX - Ctx.HX - LX * TBot, CX + Ctx.HX - LX * TBot
		const BZ0, BZ1 = CZ - Ctx.HZ - LZ * TBot, CZ + Ctx.HZ - LZ * TBot
		const UX0, UX1 = CX - Ctx.HX - LX * TTop, CX + Ctx.HX - LX * TTop
		const UZ0, UZ1 = CZ - Ctx.HZ - LZ * TTop, CZ + Ctx.HZ - LZ * TTop
		const DX, DZ = UX0 - BX0, UZ0 - BZ0
		if math.abs(DX) <= 1e-5 or math.abs(DZ) <= 1e-5 then
			const MinX, MaxX, MinZ, MaxZ = math.min(BX0, UX0), math.max(BX1, UX1), math.min(BZ0, UZ0), math.max(BZ1, UZ1)
			PolyAX[1], PolyAZ[1], PolyAX[2], PolyAZ[2] = MinX, MaxZ, MaxX, MaxZ
			PolyAX[3], PolyAZ[3], PolyAX[4], PolyAZ[4] = MaxX, MinZ, MinX, MinZ
			return 4
		end
		local AX0, AX1, AZ0, AZ1, CX0, CX1, CZ0, CZ1, RelZ = BX0, BX1, BZ0, BZ1, UX0, UX1, UZ0, UZ1, DZ
		if DX < 0 then
			AX0, AX1, AZ0, AZ1, CX0, CX1, CZ0, CZ1, RelZ = UX0, UX1, UZ0, UZ1, BX0, BX1, BZ0, BZ1, -DZ
		end
		if RelZ > 0 then
			PolyAX[1], PolyAZ[1], PolyAX[2], PolyAZ[2], PolyAX[3], PolyAZ[3] = AX0, AZ1, CX0, CZ1, CX1, CZ1
			PolyAX[4], PolyAZ[4], PolyAX[5], PolyAZ[5], PolyAX[6], PolyAZ[6] = CX1, CZ0, AX1, AZ0, AX0, AZ0
		else
			PolyAX[1], PolyAZ[1], PolyAX[2], PolyAZ[2], PolyAX[3], PolyAZ[3] = AX0, AZ1, AX1, AZ1, CX1, CZ1
			PolyAX[4], PolyAZ[4], PolyAX[5], PolyAZ[5], PolyAX[6], PolyAZ[6] = CX1, CZ0, CX0, CZ0, AX0, AZ0
		end
		return 6
	end
	const AxisRX: number, AxisRY: number, AxisRZ: number = Ctx.RX * Ctx.HX, Ctx.RY * Ctx.HX, Ctx.RZ * Ctx.HX
	const AxisUX: number, AxisUY: number, AxisUZ: number = Ctx.UX * Ctx.HY, Ctx.UY * Ctx.HY, Ctx.UZ * Ctx.HY
	const AxisFX: number, AxisFY: number, AxisFZ: number = Ctx.FX * Ctx.HZ, Ctx.FY * Ctx.HZ, Ctx.FZ * Ctx.HZ
	const Verts: { vector }, VertCount: number = Ctx.Verts, Ctx.VertCount

	local N = 0
	for K = 1, VertCount do
		const V = Verts[K]
		const PX = CX + AxisRX * V.x + AxisUX * V.y + AxisFX * V.z
		const PY = CY + AxisRY * V.x + AxisUY * V.y + AxisFY * V.z
		const PZ = CZ + AxisRZ * V.x + AxisUZ * V.y + AxisFZ * V.z
		const T = math.clamp((PY - PlaneA - PlaneBX * PX - PlaneBZ * PZ) / LyEff, 0, MAX_SHADOW_T)
		N += 1
		SrcX[N] = PX - LX * T
		SrcZ[N] = PZ - LZ * T
	end

	const HullN = ConvexHull(N)
	if HullN < 3 or HullN > MAX_HULL then
		return 0
	end

	for I = 1, HullN do
		const K = HullIdx[HullN - I + 1]
		PolyAX[I], PolyAZ[I] = SrcX[K], SrcZ[K]
	end
	return HullN
end

--[=[
	Clips the projected caster hull against receiver slot `S`, deduplicates/simplifies
	the polygon, writes vertices to `S.Pts`, and caches its world bounding sphere on `S`.
	@param S any -- Receiver `Slot` descriptor.
	@param Ctx CasterContext -- Populated caster context.
]=]
function ShadowsHullHelper.BuildSlotPolygon(S: any, Ctx: CasterContext)
	const HullN = ShadowsHullHelper.ProjectHull(Ctx, S.PlaneA, S.PlaneBX, S.PlaneBZ)
	if HullN == 0 then
		S.Count, S.BoundRadius = 0, 0
		return
	end

	local Count = ClipHalfPlane(PolyAX, PolyAZ, HullN, PolyBX, PolyBZ, S.RA, S.RB, S.HalfX - S.ROff)
	if Count < 3 then
		S.Count, S.BoundRadius = 0, 0
		return
	end
	Count = ClipHalfPlane(PolyBX, PolyBZ, Count, PolyAX, PolyAZ, -S.RA, -S.RB, S.HalfX + S.ROff)
	if Count < 3 then
		S.Count, S.BoundRadius = 0, 0
		return
	end
	Count = ClipHalfPlane(PolyAX, PolyAZ, Count, PolyBX, PolyBZ, S.FA, S.FB, S.HalfZ - S.FOff)
	if Count < 3 then
		S.Count, S.BoundRadius = 0, 0
		return
	end
	Count = ClipHalfPlane(PolyBX, PolyBZ, Count, PolyAX, PolyAZ, -S.FA, -S.FB, S.HalfZ + S.FOff)
	if Count < 3 then
		S.Count, S.BoundRadius = 0, 0
		return
	end

	Count = DeduplicateAndSimplify(PolyAX, PolyAZ, Count)
	if Count < 3 then
		S.Count, S.BoundRadius = 0, 0
		return
	end

	const Pts = S.Pts :: buffer
	local MinX: number, MaxX: number, MinZ: number, MaxZ: number = math.huge, -math.huge, math.huge, -math.huge
	for I = 1, Count do
		const PX: number, PZ: number = PolyAX[I], PolyAZ[I]
		buffer.writef32(Pts, (I - 1) * 8, PX)
		buffer.writef32(Pts, (I - 1) * 8 + 4, PZ)
		if PX < MinX then
			MinX = PX
		end
		if PX > MaxX then
			MaxX = PX
		end
		if PZ < MinZ then
			MinZ = PZ
		end
		if PZ > MaxZ then
			MaxZ = PZ
		end
	end
	const CenterX: number, CenterZ: number = (MinX + MaxX) * 0.5, (MinZ + MaxZ) * 0.5
	const CenterY = S.PlaneA + S.PlaneBX * CenterX + S.PlaneBZ * CenterZ
	local MaxRadSq = 0 :: number
	for I = 1, Count do
		const DX: number, DZ: number = PolyAX[I] - CenterX, PolyAZ[I] - CenterZ
		const DY = S.PlaneBX * DX + S.PlaneBZ * DZ
		const DistSq = DX * DX + DY * DY + DZ * DZ
		if DistSq > MaxRadSq then
			MaxRadSq = DistSq
		end
	end
	S.BoundX, S.BoundY, S.BoundZ, S.BoundRadius = CenterX, CenterY, CenterZ, math.sqrt(MaxRadSq) + 0.25
	S.Count = Count
end

return ShadowsHullHelper
