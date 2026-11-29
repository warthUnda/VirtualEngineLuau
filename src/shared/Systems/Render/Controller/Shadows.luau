--!strict
--!native
--!optimize 2

--[=[
	@class Shadows
	Planar directional shadow system with cached convex-hull receiver slots and
	adaptive quality budgeting (`SetQualityBudget` / `GetQualityBudget`).
]=]

const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const ConfigsFolder = SharedFolder:WaitForChild("Configs")
const SystemsFolder = SharedFolder:WaitForChild("Systems")
const RenderRoot = SystemsFolder:WaitForChild("Render")

const RenderConfig = require(ConfigsFolder:WaitForChild("RenderConfig"))
const EcsConfigs = require(ConfigsFolder:WaitForChild("EcsConfigs"))
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const SettingsComponent = require(SystemsFolder:WaitForChild("Ecs"))
const Bvh = require(RenderRoot:WaitForChild("Core"):WaitForChild("Bvh"))
const EntityBvh = require(RenderRoot:WaitForChild("Core"):WaitForChild("EntityBvh"))
const VerticeFile = require(RenderRoot:WaitForChild("Core"):WaitForChild("VerticeFile"))
const StageHelper = require(script.Parent:WaitForChild("RenderEntityStageHelper"))
const ShadowsRayHelper = require(script.Parent:WaitForChild("ShadowsRayHelper"))
const ShadowsHullHelper = require(script.Parent:WaitForChild("ShadowsHullHelper"))

const ENABLED, SHADOW_STRENGTH = true :: boolean, 0.85 :: number
const MAX_CASTERS, MAX_RECEIVERS = 96 :: number, 4 :: number
const SHADOW_DISTANCE = 90 :: number
const DISTANCE_SQ = SHADOW_DISTANCE * SHADOW_DISTANCE :: number
const MIN_CASTER_HEIGHT, MAX_CASTER_FOOTPRINT = 1.2 :: number, 150 :: number
const MIN_SUN_HEIGHT, SUN_CHANGE_DOT = 0.08 :: number, 0.999995 :: number
const GROUND_REFRESH_FRAMES, GROUND_RAY_LIFT, MIN_RECEIVER_UP = 45 :: number, 0.25 :: number, 0.85 :: number
const SURFACE_LIFT, DEPTH_BIAS_BASE, DEPTH_BIAS_PER_STUD = 0.05 :: number, 0.04 :: number, 0.003 :: number

const POSITION_STRIDE, SIZE_STRIDE = EcsConfigs.PositionStride :: number, EcsConfigs.SizeStride :: number
const DIRECTION_STRIDE, VISUAL_STRIDE, SETTINGS_STRIDE =
	EcsConfigs.DirectionStride :: number, EcsConfigs.VisualStride :: number, EcsConfigs.SettingsStride :: number
const RENDER_MASK = SettingsComponent.RenderMask :: number
const SHAPE_ID_BIT_OFFSET, MAX_SHAPE_ID = SettingsComponent.ShapeIdBitOffset :: number, SettingsComponent.MaxShapeId :: number
const AMBIENT_LIGHT = RenderConfig.AmbientLight :: number
const DIFFUSE_LIGHT = 1 - AMBIENT_LIGHT :: number
const MAX_POLY = ShadowsHullHelper.MaxPoly :: number
const PolyAX, PolyAZ = ShadowsHullHelper.PolyAX, ShadowsHullHelper.PolyAZ

type Slot = {
	PlaneA: number, PlaneBX: number, PlaneBZ: number,
	RA: number, RB: number, ROff: number, HalfX: number,
	FA: number, FB: number, FOff: number, HalfZ: number,
	Idx: number, ColR: number, ColG: number, ColB: number, Count: number, Pts: buffer,
}

type Entry = {
	New: boolean, Seen: number, Version: number, Age: number, Shaded: boolean,
	PX: number, PY: number, PZ: number, RX: number, RY: number, RZ: number,
	UY: number, FX: number, FZ: number, SX: number, SY: number, SZ: number,
	SlotCount: number, Slots: { Slot },
}

local MaxRecomputePerFrame, CasterRebuildInterval = 24, 8
const Cache: { [number]: Entry } = {}
const CasterList: { number } = table.create(MAX_CASTERS, 0)
local CasterCount, FrameNumber, LastRebuildFrame, SunVersion = 0, 0, -1000, 0
local LastSunX, LastSunY, LastSunZ = 0, 1, 0

const Ctx: ShadowsHullHelper.CasterContext = {
	X = 0, Y = 0, Z = 0, RX = 1, RY = 0, RZ = 0, UX = 0, UY = 1, UZ = 0, FX = 0, FY = 0, FZ = 1,
	HX = 0, HY = 0, HZ = 0, LightX = 0, LightY = 1, LightZ = 0,
	Verts = VerticeFile.ShapeData[0].LocalVertices, VertCount = VerticeFile.ShapeData[0].VertexCount,
}

local Shadows = {}

local function newEntry(): Entry
	const Slots: { Slot } = table.create(MAX_RECEIVERS)
	for I = 1, MAX_RECEIVERS do
		Slots[I] = {
			PlaneA = 0, PlaneBX = 0, PlaneBZ = 0, RA = 0, RB = 0, ROff = 0, HalfX = 0,
			FA = 0, FB = 0, FOff = 0, HalfZ = 0, Idx = -1, ColR = 255, ColG = 255, ColB = 255,
			Count = 0, Pts = buffer.create(MAX_POLY * 8),
		}
	end
	return {
		New = true, Seen = 0, Version = -1, Age = 0, Shaded = false,
		PX = 0, PY = 0, PZ = 0, RX = 0, RY = 0, RZ = 0, UY = 0, FX = 0, FZ = 0, SX = 0, SY = 0, SZ = 0,
		SlotCount = 0, Slots = Slots,
	}
end

local function fillSlot(S: Slot, Storage: EcsTypes.EcsStorageTable, Hit: number, HitY: number, HitX: number, HitZ: number): boolean
	const GDir, DirOff = Storage.Direction, Hit * DIRECTION_STRIDE
	const NX, NY, NZ = buffer.readf32(GDir, DirOff + 12), buffer.readf32(GDir, DirOff + 16), buffer.readf32(GDir, DirOff + 20)
	if NY < MIN_RECEIVER_UP then return false end
	const PlaneBX, PlaneBZ = -NX / NY, -NZ / NY
	const PlaneA = HitY - PlaneBX * HitX - PlaneBZ * HitZ
	const GPos, GSize, POff = Storage.Position, Storage.Size, Hit * POSITION_STRIDE
	const GCX, GCY, GCZ = buffer.readf32(GPos, POff), buffer.readf32(GPos, POff + 4), buffer.readf32(GPos, POff + 8)
	const GRX, GRY, GRZ = buffer.readf32(GDir, DirOff), buffer.readf32(GDir, DirOff + 4), buffer.readf32(GDir, DirOff + 8)
	const GFX, GFY, GFZ = buffer.readf32(GDir, DirOff + 24), buffer.readf32(GDir, DirOff + 28), buffer.readf32(GDir, DirOff + 32)

	S.Idx, S.PlaneA, S.PlaneBX, S.PlaneBZ = Hit, PlaneA, PlaneBX, PlaneBZ
	S.RA, S.RB, S.ROff = GRX + GRY * PlaneBX, GRZ + GRY * PlaneBZ, GRY * PlaneA - (GRX * GCX + GRY * GCY + GRZ * GCZ)
	S.FA, S.FB, S.FOff = GFX + GFY * PlaneBX, GFZ + GFY * PlaneBZ, GFY * PlaneA - (GFX * GCX + GFY * GCY + GFZ * GCZ)
	S.HalfX, S.HalfZ = buffer.readf32(GSize, Hit * SIZE_STRIDE) * 0.5, buffer.readf32(GSize, Hit * SIZE_STRIDE + 8) * 0.5
	const VisOff = Hit * VISUAL_STRIDE
	S.ColR, S.ColG, S.ColB, S.Count = buffer.readu8(Storage.Visual, VisOff), buffer.readu8(Storage.Visual, VisOff + 1), buffer.readu8(Storage.Visual, VisOff + 2), 0
	return true
end

local function insideSlot(S: Slot, X: number, Z: number): boolean
	return math.abs(S.RA * X + S.RB * Z + S.ROff) <= S.HalfX and math.abs(S.FA * X + S.FB * Z + S.FOff) <= S.HalfZ
end

local function findReceivers(E: Entry, Tree: Bvh.Tree, Storage: EcsTypes.EcsStorageTable, Idx: number)
	E.Age, E.SlotCount = 0, 0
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
		if E.SlotCount >= MAX_RECEIVERS then break end
		const PX, PZ = PolyAX[I], PolyAZ[I]
		local Covered = false
		for K = 1, E.SlotCount do if insideSlot(E.Slots[K], PX, PZ) then Covered = true; break end end
		if Covered then continue end
		const H, D = ShadowsRayHelper.FindGround(Tree, Storage, PX, OriginY, PZ, Idx)
		if H < 0 then continue end
		local Known = false
		for K = 1, E.SlotCount do if E.Slots[K].Idx == H then Known = true; break end end
		if not Known and fillSlot(E.Slots[E.SlotCount + 1], Storage, H, OriginY - D, PX, PZ) then E.SlotCount += 1 end
	end
end

local function emitShadow(S: Slot, Cam: StageHelper.CameraFrame, Scratch: StageHelper.StageScratch, Out: StageHelper.StageOutput, Packed: number)
	const Verts, CamPos, CamRight, CamUp, CamLook = Scratch.ScreenVertices, Cam.Pos, Cam.Right, Cam.Up, Cam.Look
	const Pts, Count, PlaneA, PlaneBX, PlaneBZ = S.Pts, S.Count, S.PlaneA, S.PlaneBX, S.PlaneBZ
	for I = 0, Count - 1 do
		const WX, WZ = buffer.readf32(Pts, I * 8), buffer.readf32(Pts, I * 8 + 4)
		const WY = PlaneA + PlaneBX * WX + PlaneBZ * WZ + SURFACE_LIFT
		const Rel = vector.create(WX - CamPos.x, WY - CamPos.y, WZ - CamPos.z)
		const CamX, CamY, CamZ = vector.dot(Rel, CamRight), vector.dot(Rel, CamUp), vector.dot(Rel, CamLook)
		const Pull, Off = 1 - DEPTH_BIAS_BASE / math.max(CamZ, 1) - DEPTH_BIAS_PER_STUD, I * 12
		buffer.writef32(Verts, Off, CamX * Pull); buffer.writef32(Verts, Off + 4, CamY * Pull); buffer.writef32(Verts, Off + 8, CamZ * Pull)
	end
	for I = 2, Count - 1, 2 do
		StageHelper.SubmitClippedFace(Scratch, Cam, Out, 0, (I - 1) * 12, I * 12, if I + 2 <= Count then (I + 1) * 12 else -1, 1, 1, Packed, 0)
	end
end

local function rebuildCasters(CullBvh: EntityBvh.EntityBvh, Storage: EcsTypes.EcsStorageTable, VisibleCount: number, CamPos: vector)
	CasterCount = 0
	const Visible, PosBuf, SizeBuf, DirBuf = CullBvh.Visible, Storage.Position, Storage.Size, Storage.Direction
	for K = 0, VisibleCount - 1 do
		const Idx = buffer.readu32(Visible, K * 4)
		const SizeOff, PosOff, DirOff = Idx * SIZE_STRIDE, Idx * POSITION_STRIDE, Idx * DIRECTION_STRIDE
		const SX, SY, SZ = buffer.readf32(SizeBuf, SizeOff), buffer.readf32(SizeBuf, SizeOff + 4), buffer.readf32(SizeBuf, SizeOff + 8)
		if math.max(SX, SY, SZ) < MIN_CASTER_HEIGHT then continue end
		const DX, DY, DZ = buffer.readf32(PosBuf, PosOff) - CamPos.x, buffer.readf32(PosBuf, PosOff + 4) - CamPos.y, buffer.readf32(PosBuf, PosOff + 8) - CamPos.z
		if DX * DX + DY * DY + DZ * DZ > DISTANCE_SQ then continue end
		const ExtY = math.abs(buffer.readf32(DirBuf, DirOff + 4)) * SX + math.abs(buffer.readf32(DirBuf, DirOff + 16)) * SY + math.abs(buffer.readf32(DirBuf, DirOff + 28)) * SZ
		const ExtX = math.abs(buffer.readf32(DirBuf, DirOff)) * SX + math.abs(buffer.readf32(DirBuf, DirOff + 12)) * SY + math.abs(buffer.readf32(DirBuf, DirOff + 24)) * SZ
		const ExtZ = math.abs(buffer.readf32(DirBuf, DirOff + 8)) * SX + math.abs(buffer.readf32(DirBuf, DirOff + 20)) * SY + math.abs(buffer.readf32(DirBuf, DirOff + 32)) * SZ
		if ExtY < MIN_CASTER_HEIGHT or ExtX > MAX_CASTER_FOOTPRINT or ExtZ > MAX_CASTER_FOOTPRINT then continue end
		CasterCount += 1; CasterList[CasterCount] = Idx
		if CasterCount >= MAX_CASTERS then break end
	end
end

function Shadows.SetQualityBudget(MaxRecompute: number, RebuildInterval: number)
	MaxRecomputePerFrame = math.clamp(math.floor(MaxRecompute), 1, 64)
	CasterRebuildInterval = math.clamp(math.floor(RebuildInterval), 1, 60)
end

function Shadows.GetQualityBudget(): (number, number)
	return MaxRecomputePerFrame, CasterRebuildInterval
end

function Shadows.Stage(
	CullBvh: EntityBvh.EntityBvh, Storage: EcsTypes.EcsStorageTable, VisibleCount: number,
	Cam: StageHelper.CameraFrame, Scratch: StageHelper.StageScratch, Out: StageHelper.StageOutput
)
	if not ENABLED or VisibleCount <= 0 then return end
	const Sun = (Cam :: any).SunVec :: vector?
	if Sun == nil or Sun.y < MIN_SUN_HEIGHT then return end
	const SunX, SunY, SunZ = Sun.x, Sun.y, Sun.z

	FrameNumber += 1
	if SunX * LastSunX + SunY * LastSunY + SunZ * LastSunZ < SUN_CHANGE_DOT then
		SunVersion += 1; LastSunX, LastSunY, LastSunZ = SunX, SunY, SunZ
	end
	Ctx.LightX, Ctx.LightY, Ctx.LightZ = SunX, SunY, SunZ

	if FrameNumber - LastRebuildFrame >= CasterRebuildInterval then
		LastRebuildFrame = FrameNumber
		rebuildCasters(CullBvh, Storage, VisibleCount, Cam.Pos)
	end

	const PosBuf, SizeBuf, DirBuf, SetBuf, Tree = Storage.Position, Storage.Size, Storage.Direction, Storage.Settings, CullBvh.Tree
	const Illum = AMBIENT_LIGHT + DIFFUSE_LIGHT * SunY * (1 - SHADOW_STRENGTH)
	local Budget = MaxRecomputePerFrame

	for I = 1, CasterCount do
		const Idx = CasterList[I]
		const Settings = buffer.readu32(SetBuf, Idx * SETTINGS_STRIDE)
		if bit32.band(Settings, RENDER_MASK) ~= RENDER_MASK then continue end
		const PosOff, SizeOff, DirOff = Idx * POSITION_STRIDE, Idx * SIZE_STRIDE, Idx * DIRECTION_STRIDE
		const CX, CY, CZ = buffer.readf32(PosBuf, PosOff), buffer.readf32(PosBuf, PosOff + 4), buffer.readf32(PosBuf, PosOff + 8)
		const SX, SY, SZ = buffer.readf32(SizeBuf, SizeOff), buffer.readf32(SizeBuf, SizeOff + 4), buffer.readf32(SizeBuf, SizeOff + 8)
		if SX <= 0 or SY <= 0 or SZ <= 0 then continue end
		const RX, RY, RZ = buffer.readf32(DirBuf, DirOff), buffer.readf32(DirBuf, DirOff + 4), buffer.readf32(DirBuf, DirOff + 8)
		const UX, UY, UZ = buffer.readf32(DirBuf, DirOff + 12), buffer.readf32(DirBuf, DirOff + 16), buffer.readf32(DirBuf, DirOff + 20)
		const FX, FY, FZ = buffer.readf32(DirBuf, DirOff + 24), buffer.readf32(DirBuf, DirOff + 28), buffer.readf32(DirBuf, DirOff + 32)

		local E = Cache[Idx]
		if E == nil then E = newEntry(); Cache[Idx] = E end
		E.Seen, E.Age = FrameNumber, E.Age + 1

		const Moved = not E.New and (E.PX ~= CX or E.PY ~= CY or E.PZ ~= CZ or E.RX ~= RX or E.RY ~= RY or E.RZ ~= RZ or E.UY ~= UY or E.FX ~= FX or E.FZ ~= FZ or E.SX ~= SX or E.SY ~= SY or E.SZ ~= SZ)
		const Stale = E.Version ~= SunVersion or E.Age >= GROUND_REFRESH_FRAMES
		if Moved or (Stale and Budget > 0) then
			Budget -= 1
			Ctx.X, Ctx.Y, Ctx.Z, Ctx.HX, Ctx.HY, Ctx.HZ = CX, CY, CZ, SX * 0.5, SY * 0.5, SZ * 0.5
			Ctx.RX, Ctx.RY, Ctx.RZ, Ctx.UX, Ctx.UY, Ctx.UZ, Ctx.FX, Ctx.FY, Ctx.FZ = RX, RY, RZ, UX, UY, UZ, FX, FY, FZ
			const Shape = VerticeFile.ShapeData[bit32.band(bit32.rshift(Settings, SHAPE_ID_BIT_OFFSET), MAX_SHAPE_ID)] or VerticeFile.ShapeData[0]
			Ctx.Verts, Ctx.VertCount = Shape.LocalVertices, Shape.VertexCount

			E.Version = SunVersion
			if Moved or E.New or E.Age >= GROUND_REFRESH_FRAMES then findReceivers(E, Tree, Storage, Idx) end
			const TopY = CY + math.abs(RY) * Ctx.HX + math.abs(UY) * Ctx.HY + math.abs(FY) * Ctx.HZ
			E.Shaded = not ShadowsRayHelper.CanSeeSun(Tree, Storage, Idx, CX, TopY, CZ, SunX, SunY, SunZ)
			if not E.Shaded then
				for K = 1, E.SlotCount do ShadowsHullHelper.BuildSlotPolygon(E.Slots[K], Ctx) end
			end
			E.New, E.PX, E.PY, E.PZ = false, CX, CY, CZ
			E.RX, E.RY, E.RZ, E.UY, E.FX, E.FZ, E.SX, E.SY, E.SZ = RX, RY, RZ, UY, FX, FZ, SX, SY, SZ
		end

		if not E.Shaded then
			for K = 1, E.SlotCount do
				const S = E.Slots[K]
				if S.Count >= 3 then emitShadow(S, Cam, Scratch, Out, StageHelper.PackLitColor(S.ColR, S.ColG, S.ColB, Illum)) end
			end
		end
	end

	if FrameNumber % 600 == 0 then
		for Key, E in Cache do if FrameNumber - E.Seen > 600 then Cache[Key] = nil end end
	end
end

function Shadows.Clear()
	table.clear(Cache); CasterCount, LastRebuildFrame, SunVersion = 0, -1000, SunVersion + 1
end

return Shadows
