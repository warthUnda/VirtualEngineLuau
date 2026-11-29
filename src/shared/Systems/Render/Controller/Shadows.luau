--!strict
--!native
--!optimize 2

--[=[
	@class Shadows
	Cheap sun shadows. Lives next to RenderEntityStageHelper in Render/Controller.

	The renderer is flat shaded so a shadow is just a darker flat polygon lying on whatever is under
	a caster. No shadow map, nothing per pixel, the normal triangle path draws it.

	Rough idea:
	  - light direction is the same SunVec the faces are lit with, so shadows always match the shading
	  - every caster is an oriented box or one of the round shapes (sphere, cylinder, wedge). a ray straight
	    down from its middle finds what it's standing on, then a few more rays down from the edges of its shadow
	    find any other parts the shadow runs onto (up to MAX_RECEIVERS, so it carries on over a pavement -> grass
	    edge instead of just stopping)
	  - for every receiver the caster's own vertices (the 8 corners for a box, the mesh points for a sphere or
	    cylinder) get slid along the light onto that receiver's top plane, the convex hull of that is the shadow,
	    and it's clipped to the receiver's top so it can't hang off the edge
	  - one ray from the top of the caster toward the sun checks it can actually see the sun. if something big
	    is in the way (a tree, a wall, a roof) it's already in shade and doesn't cast
	  - shadow colour = the receiver's own colour with the direct light turned down, so it follows the time of day
	  - everything is cached per entity and only rebuilt when the caster moves, the sun moved a bit,
	    or every once in a while for the ground. rebuilds are budgeted per frame
	  - the caster list is only rebuilt every few frames

	Things it can't do: only lands on tops that are close to flat (floors, platforms, gentle ramps), hard edges,
	and it only runs on the path where the main thread stages the triangles (<= ParallelStageEntityThreshold).
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const ConfigsFolder = SharedFolder:WaitForChild("Configs")
const SystemsFolder = SharedFolder:WaitForChild("Systems")
const RenderRoot = SystemsFolder:WaitForChild("Render")

-- Libraries --
const RenderConfig = require(ConfigsFolder:WaitForChild("RenderConfig"))
const EcsConfigs = require(ConfigsFolder:WaitForChild("EcsConfigs"))
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const SettingsComponent = require(SystemsFolder:WaitForChild("Ecs"))
const Bvh = require(RenderRoot:WaitForChild("Core"):WaitForChild("Bvh"))
const EntityBvh = require(RenderRoot:WaitForChild("Core"):WaitForChild("EntityBvh"))
const VerticeFile = require(RenderRoot:WaitForChild("Core"):WaitForChild("VerticeFile"))
const StageHelper = require(RenderRoot:WaitForChild("Controller"):WaitForChild("RenderEntityStageHelper"))

-- Tunables --
const ENABLED = true :: boolean
const SHADOW_STRENGTH = 0.85 :: number -- 0 = no shadow, 1 = direct light fully gone (ambient only)

const MAX_CASTERS = 96 :: number -- nearest N casters in range
const MAX_RECEIVERS = 4 :: number -- how many different parts one shadow can land on
const MAX_RECOMPUTE_PER_FRAME = 24 :: number -- how many stale shadows we rebuild per frame (moved casters ignore this)
const CASTER_REBUILD_INTERVAL = 8 :: number -- frames between caster list refreshes
const SHADOW_DISTANCE = 90 :: number -- studs from the camera
const MIN_CASTER_HEIGHT = 1.2 :: number -- anything shorter than this (floors, rugs) doesn't cast
const MAX_CASTER_FOOTPRINT = 150 :: number -- anything wider than this (baseplates) doesn't cast

const MIN_SUN_HEIGHT = 0.08 :: number -- sun Y below this and there's nothing worth shadowing
const SHADOW_SUN_HEIGHT_FLOOR = 0.15 :: number -- low sun gets clamped to this so shadows get long but not infinite
const MAX_SHADOW_LENGTH = 40 :: number -- studs

const OCCLUDER_RAY_MAX = 200 :: number -- how far toward the sun we look for something blocking it
const OCCLUDER_MIN_SIZE = 2 :: number -- things smaller than this (in every direction) don't block the sun, otherwise thin poles flicker whole shadows off

const SUN_CHANGE_DOT = 0.999995 :: number -- about 0.18 degrees of sun movement before cached shadows go stale
const GROUND_REFRESH_FRAMES = 45 :: number
const GROUND_RAY_LIFT = 0.25 :: number -- rays start this far above the caster's lowest point
const GROUND_RAY_MAX = 300 :: number
const MIN_RECEIVER_UP = 0.85 :: number -- a surface can be a bit tilted, but not steeper than this

const SURFACE_LIFT = 0.05 :: number -- studs above the floor so it doesn't sit inside it
-- the shadow also gets pulled toward the camera along the view ray (doesn't move it on screen) so it wins the depth test
-- against the floor. far away the floor's depth gets coarse so the pull grows with distance.
-- if the shadow still pokes into the ground raise these, if the bottoms of boxes get darkened lower them
const DEPTH_BIAS_BASE = 0.04 :: number -- studs
const DEPTH_BIAS_PER_STUD = 0.003 :: number

-- Configs --
const POSITION_STRIDE = EcsConfigs.PositionStride :: number
const SIZE_STRIDE = EcsConfigs.SizeStride :: number
const DIRECTION_STRIDE = EcsConfigs.DirectionStride :: number
const VISUAL_STRIDE = EcsConfigs.VisualStride :: number
const SETTINGS_STRIDE = EcsConfigs.SettingsStride :: number
const RENDER_MASK = SettingsComponent.RenderMask :: number
const SHAPE_ID_BIT_OFFSET = SettingsComponent.ShapeIdBitOffset :: number
const MAX_SHAPE_ID = SettingsComponent.MaxShapeId :: number
const AMBIENT_LIGHT = RenderConfig.AmbientLight :: number
const DIFFUSE_LIGHT = 1 - AMBIENT_LIGHT :: number

const MAX_SHADOW_T = MAX_SHADOW_LENGTH :: number
const DISTANCE_SQ = SHADOW_DISTANCE * SHADOW_DISTANCE :: number
-- a round caster's hull can have a lot more points than a box's 8, and the 4 clips can add 4 more.
-- the polygon also goes through Scratch.ScreenVertices (MaxShapeVertices * 12 bytes), which is far bigger than this
const MAX_POLY = 40 :: number
const MAX_HULL = MAX_POLY - 4 :: number

-- one part a shadow lands on
type Slot = {
	-- the plane the shadow lies on: y = PlaneA + PlaneBX * x + PlaneBZ * z (the receiver's own top, so tilted floors work)
	PlaneA: number, PlaneBX: number, PlaneBZ: number,
	-- the receiver's top as four half planes in world (x, z): |RA*x + RB*z + ROff| <= HalfX and |FA*x + FB*z + FOff| <= HalfZ
	RA: number, RB: number, ROff: number, HalfX: number,
	FA: number, FB: number, FOff: number, HalfZ: number,
	Idx: number, -- which entity this is
	ColR: number, ColG: number, ColB: number,
	Count: number, -- polygon vertex count, 0 = nothing to draw
	Pts: buffer, -- Count * (f32 x, f32 z), already wound the way the rasterizer wants (top face)
}

type Entry = {
	New: boolean,
	Seen: number,
	Version: number, -- which SunVersion this was built for
	Age: number, -- frames since we last ray tested the ground
	Shaded: boolean, -- something is blocking the sun, so this caster doesn't cast
	-- what the caster looked like when we built this
	PX: number, PY: number, PZ: number,
	RX: number, RY: number, RZ: number,
	UY: number,
	FX: number, FZ: number,
	SX: number, SY: number, SZ: number,
	SlotCount: number,
	Slots: { Slot },
}

-- State --
const Cache: { [number]: Entry } = {}
const CasterList: { number } = table.create(MAX_CASTERS, 0)
local CasterCount = 0
local FrameNumber = 0
local LastRebuildFrame = -1000
local SunVersion = 0
local LastSunX, LastSunY, LastSunZ = 0, 1, 0

-- the caster we're building right now. Stage fills these so the helpers don't need twenty arguments each
local CasterX, CasterY, CasterZ = 0, 0, 0
local CasterRX, CasterRY, CasterRZ = 1, 0, 0
local CasterUX, CasterUY, CasterUZ = 0, 1, 0
local CasterFX, CasterFY, CasterFZ = 0, 0, 1
local CasterHX, CasterHY, CasterHZ = 0, 0, 0
local LightX, LightY, LightZ = 0, 1, 0
-- the caster's shape: the unit vertices that get stretched by its half size and slid along the light
local CasterVerts: { vector } = VerticeFile.ShapeData[0].LocalVertices
local CasterVertCount = VerticeFile.ShapeData[0].VertexCount

-- scratch tables, reused so we're not allocating every frame
const SrcX: { number } = table.create(64, 0)
const SrcZ: { number } = table.create(64, 0)
const Order: { number } = table.create(64, 0)
const HullIdx: { number } = table.create(130, 0)
const PolyAX: { number } = table.create(MAX_POLY, 0)
const PolyAZ: { number } = table.create(MAX_POLY, 0)
const PolyBX: { number } = table.create(MAX_POLY, 0)
const PolyBZ: { number } = table.create(MAX_POLY, 0)

-- the bvh visitors can't take extra arguments so the ray stuff lives up here
const RayIn: Bvh.Ray = { Origin = vector.zero, Direction = vector.create(0, -1, 0) }
local RayPos: buffer = buffer.create(0)
local RaySize: buffer = buffer.create(0)
local RayDir: buffer = buffer.create(0)
local RayOX, RayOY, RayOZ = 0, 0, 0
local RayDX, RayDY, RayDZ = 0, -1, 0
local RaySkip = -1
local RayHitIdx = -1
local RayHitDist = math.huge

local Shadows = {}

-- Local Functions --

local function newSlot(): Slot
	return {
		PlaneA = 0, PlaneBX = 0, PlaneBZ = 0,
		RA = 0, RB = 0, ROff = 0, HalfX = 0,
		FA = 0, FB = 0, FOff = 0, HalfZ = 0,
		Idx = -1,
		ColR = 255, ColG = 255, ColB = 255,
		Count = 0,
		Pts = buffer.create(MAX_POLY * 8),
	}
end

local function newEntry(): Entry
	const Slots: { Slot } = table.create(MAX_RECEIVERS)
	for I = 1, MAX_RECEIVERS do
		Slots[I] = newSlot()
	end
	return {
		New = true, Seen = 0, Version = -1, Age = 0, Shaded = false,
		PX = 0, PY = 0, PZ = 0, RX = 0, RY = 0, RZ = 0, UY = 0, FX = 0, FZ = 0, SX = 0, SY = 0, SZ = 0,
		SlotCount = 0,
		Slots = Slots,
	}
end

-- clips [TMin, TMax] against one slab of a box, same as the one in EntityBvh
local function slabAxis(O: number, D: number, H: number, TMin: number, TMax: number): (number, number)
	if math.abs(D) < 1e-9 then
		if math.abs(O) > H then
			return math.huge, -math.huge
		end
		return TMin, TMax
	end
	const Inv = 1 / D
	local T1, T2 = (-H - O) * Inv, (H - O) * Inv
	if T1 > T2 then
		T1, T2 = T2, T1
	end
	return math.max(TMin, T1), math.min(TMax, T2)
end

-- ray against one oriented box. gives back the entry distance, or nil on a miss.
-- boxes the ray starts inside (or that are behind it) are ignored, same as EntityBvh.Raycast
local function rayHitsBox(Idx: number, MaxDist: number): number?
	const PosOff, SizeOff, DirOff = Idx * POSITION_STRIDE, Idx * SIZE_STRIDE, Idx * DIRECTION_STRIDE
	const RX, RY, RZ = buffer.readf32(RayDir, DirOff), buffer.readf32(RayDir, DirOff + 4), buffer.readf32(RayDir, DirOff + 8)
	const UX, UY, UZ = buffer.readf32(RayDir, DirOff + 12), buffer.readf32(RayDir, DirOff + 16), buffer.readf32(RayDir, DirOff + 20)
	const FX, FY, FZ = buffer.readf32(RayDir, DirOff + 24), buffer.readf32(RayDir, DirOff + 28), buffer.readf32(RayDir, DirOff + 32)

	const RelX = RayOX - buffer.readf32(RayPos, PosOff)
	const RelY = RayOY - buffer.readf32(RayPos, PosOff + 4)
	const RelZ = RayOZ - buffer.readf32(RayPos, PosOff + 8)

	-- ray into the box's own space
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

-- visitor for the ground rays. keeps the closest box (not only the distance) because we need its colour and top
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

-- visitor for the sun ray. anything big enough counts as blocking
local function visitOccluder(Idx: number, _Enter: number): number?
	if Idx == RaySkip then
		return nil
	end
	const SizeOff = Idx * SIZE_STRIDE
	const Biggest = math.max(buffer.readf32(RaySize, SizeOff), buffer.readf32(RaySize, SizeOff + 4), buffer.readf32(RaySize, SizeOff + 8))
	if Biggest < OCCLUDER_MIN_SIZE then
		return nil
	end
	const T = rayHitsBox(Idx, OCCLUDER_RAY_MAX)
	if T ~= nil then
		RayHitIdx = Idx
	end
	return T
end

-- one ray straight down. gives back the entity index of whatever it hit first (-1 for nothing) and how far it went
local function findGround(Tree: Bvh.Tree, Storage: EcsTypes.EcsStorageTable, OX: number, OY: number, OZ: number, Skip: number): (number, number)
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

-- true if nothing big is between the top of the current caster and the sun
local function canSeeSun(Tree: Bvh.Tree, Storage: EcsTypes.EcsStorageTable, Skip: number): boolean
	const Top = CasterY + math.abs(CasterRY) * CasterHX + math.abs(CasterUY) * CasterHY + math.abs(CasterFY) * CasterHZ
	RayPos, RaySize, RayDir = Storage.Position, Storage.Size, Storage.Direction
	RayOX, RayOY, RayOZ = CasterX, Top, CasterZ
	RayDX, RayDY, RayDZ = LightX, LightY, LightZ
	RaySkip = Skip
	RayHitIdx = -1
	RayIn.Origin = vector.create(CasterX, Top, CasterZ)
	RayIn.Direction = vector.create(LightX, LightY, LightZ)
	Bvh.Raycast(Tree, RayIn, OCCLUDER_RAY_MAX, visitOccluder)
	return RayHitIdx < 0
end

-- Andrew's monotone chain over SrcX/SrcZ[1..N]. indices end up in HullIdx, counter clockwise
-- (x to the right, z up). returns how many points the hull has
local function convexHull(N: number): number
	for I = 1, N do
		Order[I] = I
	end
	-- insertion sort by (x, z). N is at most a few dozen so this is fine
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
	return Count - 1 -- the last point is just the first one again
end

-- keeps the part of the polygon where A*x + B*z <= D (Sutherland-Hodgman, one plane). returns the new vertex count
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

-- slides the current caster's vertices along the light onto a plane (y = A + BX*x + BZ*z) and leaves the hull
-- in PolyAX/PolyAZ, wound the way the rasterizer wants. returns the point count, 0 if there's no hull.
-- the vertices come from the caster's shape, so a sphere casts a round shadow and a box still gets its 8 corners
local function projectHull(PlaneA: number, PlaneBX: number, PlaneBZ: number): number
	const LyEff = math.max(LightY - PlaneBX * LightX - PlaneBZ * LightZ, SHADOW_SUN_HEIGHT_FLOOR)
	const AxisRX, AxisRY, AxisRZ = CasterRX * CasterHX, CasterRY * CasterHX, CasterRZ * CasterHX
	const AxisUX, AxisUY, AxisUZ = CasterUX * CasterHY, CasterUY * CasterHY, CasterUZ * CasterHY
	const AxisFX, AxisFY, AxisFZ = CasterFX * CasterHZ, CasterFY * CasterHZ, CasterFZ * CasterHZ

	local N = 0
	for K = 1, CasterVertCount do
		const V = CasterVerts[K]
		const PX = CasterX + AxisRX * V.x + AxisUX * V.y + AxisFX * V.z
		const PY = CasterY + AxisRY * V.x + AxisUY * V.y + AxisFY * V.z
		const PZ = CasterZ + AxisRZ * V.x + AxisUZ * V.y + AxisFZ * V.z
		-- corners that are already under the plane just stay put
		const T = math.clamp((PY - PlaneA - PlaneBX * PX - PlaneBZ * PZ) / LyEff, 0, MAX_SHADOW_T)
		N += 1
		SrcX[N] = PX - LightX * T
		SrcZ[N] = PZ - LightZ * T
	end

	const HullN = convexHull(N)
	if HullN < 3 or HullN > MAX_HULL then
		return 0
	end
	-- hull comes out counter clockwise in (x, z) but the rasterizer wants top faces the other way round, so flip it
	for I = 1, HullN do
		const K = HullIdx[HullN - I + 1]
		PolyAX[I], PolyAZ[I] = SrcX[K], SrcZ[K]
	end
	return HullN
end

-- fills a slot from a ray hit. returns false if that surface is too steep to take a shadow
local function fillSlot(S: Slot, Storage: EcsTypes.EcsStorageTable, Hit: number, HitY: number, HitX: number, HitZ: number): boolean
	const GDir = Storage.Direction
	const DirOff = Hit * DIRECTION_STRIDE
	const NX, NY, NZ = buffer.readf32(GDir, DirOff + 12), buffer.readf32(GDir, DirOff + 16), buffer.readf32(GDir, DirOff + 20)
	if NY < MIN_RECEIVER_UP then
		return false
	end

	-- plane through the spot the ray hit, tilted like the receiver's top
	const PlaneBX, PlaneBZ = -NX / NY, -NZ / NY
	const PlaneA = HitY - PlaneBX * HitX - PlaneBZ * HitZ

	const GPos, GSize = Storage.Position, Storage.Size
	const GCX, GCY, GCZ = buffer.readf32(GPos, Hit * POSITION_STRIDE), buffer.readf32(GPos, Hit * POSITION_STRIDE + 4), buffer.readf32(GPos, Hit * POSITION_STRIDE + 8)
	const GRX, GRY, GRZ = buffer.readf32(GDir, DirOff), buffer.readf32(GDir, DirOff + 4), buffer.readf32(GDir, DirOff + 8)
	const GFX, GFY, GFZ = buffer.readf32(GDir, DirOff + 24), buffer.readf32(GDir, DirOff + 28), buffer.readf32(GDir, DirOff + 32)

	-- the receiver's local x / z of a point on our plane are linear in world (x, z), so each side of its top is one half plane
	S.Idx = Hit
	S.PlaneA, S.PlaneBX, S.PlaneBZ = PlaneA, PlaneBX, PlaneBZ
	S.RA, S.RB = GRX + GRY * PlaneBX, GRZ + GRY * PlaneBZ
	S.ROff = GRY * PlaneA - (GRX * GCX + GRY * GCY + GRZ * GCZ)
	S.HalfX = buffer.readf32(GSize, Hit * SIZE_STRIDE) * 0.5
	S.FA, S.FB = GFX + GFY * PlaneBX, GFZ + GFY * PlaneBZ
	S.FOff = GFY * PlaneA - (GFX * GCX + GFY * GCY + GFZ * GCZ)
	S.HalfZ = buffer.readf32(GSize, Hit * SIZE_STRIDE + 8) * 0.5

	const VisOff = Hit * VISUAL_STRIDE
	S.ColR = buffer.readu8(Storage.Visual, VisOff)
	S.ColG = buffer.readu8(Storage.Visual, VisOff + 1)
	S.ColB = buffer.readu8(Storage.Visual, VisOff + 2)
	S.Count = 0
	return true
end

-- is this (x, z) over the top of the slot's receiver?
local function insideSlot(S: Slot, X: number, Z: number): boolean
	return math.abs(S.RA * X + S.RB * Z + S.ROff) <= S.HalfX and math.abs(S.FA * X + S.FB * Z + S.FOff) <= S.HalfZ
end

-- finds what the caster stands on plus whatever else its shadow runs over
local function findReceivers(E: Entry, Tree: Bvh.Tree, Storage: EcsTypes.EcsStorageTable, Idx: number)
	E.Age = 0
	E.SlotCount = 0

	const Bottom = CasterY - (math.abs(CasterRY) * CasterHX + math.abs(CasterUY) * CasterHY + math.abs(CasterFY) * CasterHZ)
	const OriginY = Bottom + GROUND_RAY_LIFT

	-- the one under the middle of the caster
	local RefA, RefBX, RefBZ = Bottom, 0, 0
	const Hit, Dist = findGround(Tree, Storage, CasterX, OriginY, CasterZ, Idx)
	if Hit >= 0 and fillSlot(E.Slots[1], Storage, Hit, OriginY - Dist, CasterX, CasterZ) then
		E.SlotCount = 1
		const First = E.Slots[1]
		RefA, RefBX, RefBZ = First.PlaneA, First.PlaneBX, First.PlaneBZ
	end

	-- then drop a ray from every corner of the shadow to see what else is under it
	const HullN = projectHull(RefA, RefBX, RefBZ)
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

		const H, D = findGround(Tree, Storage, PX, OriginY, PZ, Idx)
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

-- builds the polygon for one receiver: shadow on its plane, cut to its top so it can't hang off the edge
local function buildSlotPolygon(S: Slot)
	const HullN = projectHull(S.PlaneA, S.PlaneBX, S.PlaneBZ)
	if HullN == 0 then
		S.Count = 0
		return
	end

	local Count = clipHalfPlane(PolyAX, PolyAZ, HullN, PolyBX, PolyBZ, S.RA, S.RB, S.HalfX - S.ROff)
	if Count < 3 then S.Count = 0 return end
	Count = clipHalfPlane(PolyBX, PolyBZ, Count, PolyAX, PolyAZ, -S.RA, -S.RB, S.HalfX + S.ROff)
	if Count < 3 then S.Count = 0 return end
	Count = clipHalfPlane(PolyAX, PolyAZ, Count, PolyBX, PolyBZ, S.FA, S.FB, S.HalfZ - S.FOff)
	if Count < 3 then S.Count = 0 return end
	Count = clipHalfPlane(PolyBX, PolyBZ, Count, PolyAX, PolyAZ, -S.FA, -S.FB, S.HalfZ + S.FOff)
	if Count < 3 then S.Count = 0 return end

	const Pts = S.Pts
	for I = 1, Count do
		buffer.writef32(Pts, (I - 1) * 8, PolyAX[I])
		buffer.writef32(Pts, (I - 1) * 8 + 4, PolyAZ[I])
	end
	S.Count = Count
end

-- (re)builds everything for the current caster (set up by Stage before this is called)
local function buildShadow(
	E: Entry, Tree: Bvh.Tree, Storage: EcsTypes.EcsStorageTable, Idx: number,
	RefreshGround: boolean
)
	E.Version = SunVersion

	if RefreshGround then
		findReceivers(E, Tree, Storage, Idx)
	end

	-- if something is in the way of the sun this thing is in shade already, it doesn't throw a shadow
	E.Shaded = not canSeeSun(Tree, Storage, Idx)
	if E.Shaded then
		return
	end

	for I = 1, E.SlotCount do
		buildSlotPolygon(E.Slots[I])
	end
end

-- moves one polygon into camera space and feeds it to the normal untextured stream as a fan of quads
local function emitShadow(
	S: Slot,
	Cam: StageHelper.CameraFrame,
	Scratch: StageHelper.StageScratch,
	Out: StageHelper.StageOutput,
	Packed: number
)
	const Verts = Scratch.ScreenVertices
	const CamPos, CamRight, CamUp, CamLook = Cam.Pos, Cam.Right, Cam.Up, Cam.Look
	const Pts, Count = S.Pts, S.Count
	const PlaneA, PlaneBX, PlaneBZ = S.PlaneA, S.PlaneBX, S.PlaneBZ
	for I = 0, Count - 1 do
		const WX, WZ = buffer.readf32(Pts, I * 8), buffer.readf32(Pts, I * 8 + 4)
		const WY = PlaneA + PlaneBX * WX + PlaneBZ * WZ + SURFACE_LIFT
		const Rel = vector.create(WX - CamPos.x, WY - CamPos.y, WZ - CamPos.z)
		const CamX, CamY, CamZ = vector.dot(Rel, CamRight), vector.dot(Rel, CamUp), vector.dot(Rel, CamLook)
		-- scaling a camera space point doesn't move it on screen, it only makes it closer
		const Pull = 1 - DEPTH_BIAS_BASE / math.max(CamZ, 1) - DEPTH_BIAS_PER_STUD
		const Off = I * 12
		buffer.writef32(Verts, Off, CamX * Pull)
		buffer.writef32(Verts, Off + 4, CamY * Pull)
		buffer.writef32(Verts, Off + 8, CamZ * Pull)
	end

	-- vertex k (1 based) sits at (k - 1) * 12. quads are (1, i, i+1, i+2), the last one turns into a triangle if we run out
	for I = 2, Count - 1, 2 do
		const V3Off = if I + 2 <= Count then (I + 1) * 12 else -1
		StageHelper.SubmitClippedFace(Scratch, Cam, Out, 0, (I - 1) * 12, I * 12, V3Off, 1, 1, Packed, 0)
	end
end

-- picks the nearest tall boxes in range. only runs every few frames
local function rebuildCasters(CullBvh: EntityBvh.EntityBvh, Storage: EcsTypes.EcsStorageTable, VisibleCount: number, CamPos: vector)
	CasterCount = 0
	const Visible = CullBvh.Visible
	const PosBuf, SizeBuf, DirBuf = Storage.Position, Storage.Size, Storage.Direction

	for K = 0, VisibleCount - 1 do
		const Idx = buffer.readu32(Visible, K * 4)
		const SizeOff = Idx * SIZE_STRIDE
		const SX, SY, SZ = buffer.readf32(SizeBuf, SizeOff), buffer.readf32(SizeBuf, SizeOff + 4), buffer.readf32(SizeBuf, SizeOff + 8)
		if math.max(SX, SY, SZ) < MIN_CASTER_HEIGHT then
			continue
		end

		const PosOff = Idx * POSITION_STRIDE
		const DX = buffer.readf32(PosBuf, PosOff) - CamPos.x
		const DY = buffer.readf32(PosBuf, PosOff + 4) - CamPos.y
		const DZ = buffer.readf32(PosBuf, PosOff + 8) - CamPos.z
		if DX * DX + DY * DY + DZ * DZ > DISTANCE_SQ then
			continue
		end

		-- how far the rotated box actually reaches along each world axis
		const DirOff = Idx * DIRECTION_STRIDE
		const ExtY = math.abs(buffer.readf32(DirBuf, DirOff + 4)) * SX
			+ math.abs(buffer.readf32(DirBuf, DirOff + 16)) * SY
			+ math.abs(buffer.readf32(DirBuf, DirOff + 28)) * SZ
		if ExtY < MIN_CASTER_HEIGHT then
			continue
		end
		const ExtX = math.abs(buffer.readf32(DirBuf, DirOff)) * SX
			+ math.abs(buffer.readf32(DirBuf, DirOff + 12)) * SY
			+ math.abs(buffer.readf32(DirBuf, DirOff + 24)) * SZ
		const ExtZ = math.abs(buffer.readf32(DirBuf, DirOff + 8)) * SX
			+ math.abs(buffer.readf32(DirBuf, DirOff + 20)) * SY
			+ math.abs(buffer.readf32(DirBuf, DirOff + 32)) * SZ
		if ExtX > MAX_CASTER_FOOTPRINT or ExtZ > MAX_CASTER_FOOTPRINT then
			continue
		end

		CasterCount += 1
		CasterList[CasterCount] = Idx
		if CasterCount >= MAX_CASTERS then
			break
		end
	end
end

-- Functions --

--[=[
	Adds this frame's shadow polygons to the untextured triangles in `Out`.
	Call it right after StageEntitiesDual, then read Out.UntexCount again (it grew).
	@param CullBvh -- the renderer's CullBvh, already updated and culled this frame
	@param Storage -- the ORIGINAL ecs storage, not the packed one (the tree ids point into the original)
	@param VisibleCount -- what EntityBvh.Cull gave back
]=]
function Shadows.Stage(
	CullBvh: EntityBvh.EntityBvh,
	Storage: EcsTypes.EcsStorageTable,
	VisibleCount: number,
	Cam: StageHelper.CameraFrame,
	Scratch: StageHelper.StageScratch,
	Out: StageHelper.StageOutput
)
	if not ENABLED or VisibleCount <= 0 then
		return
	end

	const Sun = (Cam :: any).SunVec :: vector?
	if Sun == nil then
		return -- Night.WriteLight hasn't run yet
	end
	const SunX, SunY, SunZ = Sun.x, Sun.y, Sun.z
	if SunY < MIN_SUN_HEIGHT then
		return
	end

	FrameNumber += 1
	if SunX * LastSunX + SunY * LastSunY + SunZ * LastSunZ < SUN_CHANGE_DOT then
		SunVersion += 1
		LastSunX, LastSunY, LastSunZ = SunX, SunY, SunZ
	end
	LightX, LightY, LightZ = SunX, SunY, SunZ

	if FrameNumber - LastRebuildFrame >= CASTER_REBUILD_INTERVAL then
		LastRebuildFrame = FrameNumber
		rebuildCasters(CullBvh, Storage, VisibleCount, Cam.Pos)
	end

	const PosBuf, SizeBuf, DirBuf, SetBuf = Storage.Position, Storage.Size, Storage.Direction, Storage.Settings
	const Tree = CullBvh.Tree
	-- the floor is lit with AMBIENT + DIFFUSE * (N.L) and its normal is straight up so N.L is just SunY.
	-- in shadow we only scale the direct part down
	const Illum = AMBIENT_LIGHT + DIFFUSE_LIGHT * SunY * (1 - SHADOW_STRENGTH)
	local Budget = MAX_RECOMPUTE_PER_FRAME

	for I = 1, CasterCount do
		const Idx = CasterList[I]
		const Settings = buffer.readu32(SetBuf, Idx * SETTINGS_STRIDE)
		if bit32.band(Settings, RENDER_MASK) ~= RENDER_MASK then
			continue
		end

		const PosOff, SizeOff, DirOff = Idx * POSITION_STRIDE, Idx * SIZE_STRIDE, Idx * DIRECTION_STRIDE
		const CX, CY, CZ = buffer.readf32(PosBuf, PosOff), buffer.readf32(PosBuf, PosOff + 4), buffer.readf32(PosBuf, PosOff + 8)
		const SX, SY, SZ = buffer.readf32(SizeBuf, SizeOff), buffer.readf32(SizeBuf, SizeOff + 4), buffer.readf32(SizeBuf, SizeOff + 8)
		if SX <= 0 or SY <= 0 or SZ <= 0 then
			continue
		end
		const RX, RY, RZ = buffer.readf32(DirBuf, DirOff), buffer.readf32(DirBuf, DirOff + 4), buffer.readf32(DirBuf, DirOff + 8)
		const UX, UY, UZ = buffer.readf32(DirBuf, DirOff + 12), buffer.readf32(DirBuf, DirOff + 16), buffer.readf32(DirBuf, DirOff + 20)
		const FX, FY, FZ = buffer.readf32(DirBuf, DirOff + 24), buffer.readf32(DirBuf, DirOff + 28), buffer.readf32(DirBuf, DirOff + 32)

		local E = Cache[Idx]
		if E == nil then
			E = newEntry()
			Cache[Idx] = E
		end
		E.Seen = FrameNumber
		E.Age += 1

		-- a caster that moved gets rebuilt right away, everything else shares the per frame budget
		const Moved = not E.New and (
			E.PX ~= CX or E.PY ~= CY or E.PZ ~= CZ
			or E.RX ~= RX or E.RY ~= RY or E.RZ ~= RZ or E.UY ~= UY or E.FX ~= FX or E.FZ ~= FZ
			or E.SX ~= SX or E.SY ~= SY or E.SZ ~= SZ
		)
		const Stale = E.Version ~= SunVersion or E.Age >= GROUND_REFRESH_FRAMES
		if Moved or (Stale and Budget > 0) then
			Budget -= 1
			CasterX, CasterY, CasterZ = CX, CY, CZ
			CasterRX, CasterRY, CasterRZ = RX, RY, RZ
			CasterUX, CasterUY, CasterUZ = UX, UY, UZ
			CasterFX, CasterFY, CasterFZ = FX, FY, FZ
			CasterHX, CasterHY, CasterHZ = SX * 0.5, SY * 0.5, SZ * 0.5

			-- shape of this caster, so the shadow matches what's drawn (unknown ids count as a box)
			const ShapeId = bit32.band(bit32.rshift(Settings, SHAPE_ID_BIT_OFFSET), MAX_SHAPE_ID)
			const Shape = VerticeFile.ShapeData[ShapeId] or VerticeFile.ShapeData[0]
			CasterVerts, CasterVertCount = Shape.LocalVertices, Shape.VertexCount

			buildShadow(E, Tree, Storage, Idx, Moved or E.New or E.Age >= GROUND_REFRESH_FRAMES)
			E.New = false
			E.PX, E.PY, E.PZ = CX, CY, CZ
			E.RX, E.RY, E.RZ, E.UY, E.FX, E.FZ = RX, RY, RZ, UY, FX, FZ
			E.SX, E.SY, E.SZ = SX, SY, SZ
		end

		if not E.Shaded then
			for K = 1, E.SlotCount do
				const S = E.Slots[K]
				if S.Count >= 3 then
					emitShadow(S, Cam, Scratch, Out, StageHelper.PackLitColor(S.ColR, S.ColG, S.ColB, Illum))
				end
			end
		end
	end

	-- drop casters we haven't seen in a while (freed entities, out of range)
	if FrameNumber % 600 == 0 then
		for Key, E in Cache do
			if FrameNumber - E.Seen > 600 then
				Cache[Key] = nil
			end
		end
	end
end

--[=[
	Throws away every cached shadow. Call it after you repopulate the scene.
]=]
function Shadows.Clear()
	table.clear(Cache)
	CasterCount = 0
	LastRebuildFrame = -1000
	SunVersion += 1
end

return Shadows