--!strict
--!native
--!optimize 2

--[=[
	@class ShadowsHullHelper
	2D convex-hull projection and Sutherland-Hodgman receiver-rectangle clipping
	for planar shadow generation.
]=]

const SHADOW_SUN_HEIGHT_FLOOR = 0.15 :: number
const MAX_SHADOW_T = 40 :: number
const MAX_POLY = 40 :: number
const MAX_HULL = MAX_POLY - 4 :: number

export type CasterContext = {
	X: number, Y: number, Z: number,
	RX: number, RY: number, RZ: number,
	UX: number, UY: number, UZ: number,
	FX: number, FY: number, FZ: number,
	HX: number, HY: number, HZ: number,
	LightX: number, LightY: number, LightZ: number,
	Verts: { vector },
	VertCount: number,
}

const SrcX: { number } = table.create(64, 0)
const SrcZ: { number } = table.create(64, 0)
const Order: { number } = table.create(64, 0)
const HullIdx: { number } = table.create(130, 0)
const PolyAX: { number } = table.create(MAX_POLY, 0)
const PolyAZ: { number } = table.create(MAX_POLY, 0)
const PolyBX: { number } = table.create(MAX_POLY, 0)
const PolyBZ: { number } = table.create(MAX_POLY, 0)

local ShadowsHullHelper = {
	MaxPoly = MAX_POLY,
	PolyAX = PolyAX,
	PolyAZ = PolyAZ,
}

local function convexHull(N: number): number
	for I = 1, N do
		Order[I] = I
	end
	for I = 2, N do
		const K = Order[I]
		const KX, KZ = SrcX[K], SrcZ[K]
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
			const A, B = HullIdx[Count - 1], HullIdx[Count]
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
			const A, B = HullIdx[Count - 1], HullIdx[Count]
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

local function clipHalfPlane(
	InX: { number }, InZ: { number }, N: number,
	OutX: { number }, OutZ: { number },
	A: number, B: number, D: number
): number
	local Count = 0
	local PrevX, PrevZ = InX[N], InZ[N]
	local PrevD = A * PrevX + B * PrevZ - D
	for I = 1, N do
		const CurX, CurZ = InX[I], InZ[I]
		const CurD = A * CurX + B * CurZ - D
		if CurD <= 0 then
			if PrevD > 0 then
				const T = PrevD / (PrevD - CurD)
				Count += 1
				OutX[Count], OutZ[Count] = PrevX + (CurX - PrevX) * T, PrevZ + (CurZ - PrevZ) * T
			end
			Count += 1
			OutX[Count], OutZ[Count] = CurX, CurZ
		elseif PrevD <= 0 then
			const T = PrevD / (PrevD - CurD)
			Count += 1
			OutX[Count], OutZ[Count] = PrevX + (CurX - PrevX) * T, PrevZ + (CurZ - PrevZ) * T
		end
		PrevX, PrevZ, PrevD = CurX, CurZ, CurD
	end
	return Count
end

function ShadowsHullHelper.ProjectHull(Ctx: CasterContext, PlaneA: number, PlaneBX: number, PlaneBZ: number): number
	const LyEff = math.max(Ctx.LightY - PlaneBX * Ctx.LightX - PlaneBZ * Ctx.LightZ, SHADOW_SUN_HEIGHT_FLOOR)
	const AxisRX, AxisRY, AxisRZ = Ctx.RX * Ctx.HX, Ctx.RY * Ctx.HX, Ctx.RZ * Ctx.HX
	const AxisUX, AxisUY, AxisUZ = Ctx.UX * Ctx.HY, Ctx.UY * Ctx.HY, Ctx.UZ * Ctx.HY
	const AxisFX, AxisFY, AxisFZ = Ctx.FX * Ctx.HZ, Ctx.FY * Ctx.HZ, Ctx.FZ * Ctx.HZ
	const Verts, VertCount = Ctx.Verts, Ctx.VertCount
	const CX, CY, CZ = Ctx.X, Ctx.Y, Ctx.Z
	const LX, LZ = Ctx.LightX, Ctx.LightZ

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

	const HullN = convexHull(N)
	if HullN < 3 or HullN > MAX_HULL then
		return 0
	end

	for I = 1, HullN do
		const K = HullIdx[HullN - I + 1]
		PolyAX[I], PolyAZ[I] = SrcX[K], SrcZ[K]
	end
	return HullN
end

function ShadowsHullHelper.BuildSlotPolygon(S: any, Ctx: CasterContext)
	const HullN = ShadowsHullHelper.ProjectHull(Ctx, S.PlaneA, S.PlaneBX, S.PlaneBZ)
	if HullN == 0 then
		S.Count = 0
		return
	end

	local Count = clipHalfPlane(PolyAX, PolyAZ, HullN, PolyBX, PolyBZ, S.RA, S.RB, S.HalfX - S.ROff)
	if Count < 3 then S.Count = 0; return end
	Count = clipHalfPlane(PolyBX, PolyBZ, Count, PolyAX, PolyAZ, -S.RA, -S.RB, S.HalfX + S.ROff)
	if Count < 3 then S.Count = 0; return end
	Count = clipHalfPlane(PolyAX, PolyAZ, Count, PolyBX, PolyBZ, S.FA, S.FB, S.HalfZ - S.FOff)
	if Count < 3 then S.Count = 0; return end
	Count = clipHalfPlane(PolyBX, PolyBZ, Count, PolyAX, PolyAZ, -S.FA, -S.FB, S.HalfZ + S.FOff)
	if Count < 3 then S.Count = 0; return end

	const Pts = S.Pts :: buffer
	for I = 1, Count do
		buffer.writef32(Pts, (I - 1) * 8, PolyAX[I])
		buffer.writef32(Pts, (I - 1) * 8 + 4, PolyAZ[I])
	end
	S.Count = Count
end

return ShadowsHullHelper
