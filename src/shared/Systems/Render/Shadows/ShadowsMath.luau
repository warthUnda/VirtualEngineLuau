--!strict
--!native
--!optimize 2

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Imports --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const ConfigsFolder = SharedFolder:WaitForChild("Configs")
const SystemsFolder = SharedFolder:WaitForChild("Systems")
const RenderRoot = SystemsFolder:WaitForChild("Render")

const RenderConfig = require(ConfigsFolder:WaitForChild("RenderConfig"))
const EcsConfigs = require(ConfigsFolder:WaitForChild("EcsConfigs"))
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const SettingsComponent = require(SystemsFolder:WaitForChild("Ecs"))
const EntityBvh = require(RenderRoot:WaitForChild("Culling"):WaitForChild("EntityBvh"))
const VerticeFile = require(RenderRoot:WaitForChild("Geometry"):WaitForChild("Vertice"):WaitForChild("VerticeFile"))
const RenderEmitHelper =
	require(RenderRoot:WaitForChild("Geometry"):WaitForChild("RenderStage"):WaitForChild("RenderEmitHelper"))
const StageHelper =
	require(RenderRoot:WaitForChild("Geometry"):WaitForChild("RenderStage"):WaitForChild("RenderEntityStageHelper"))
const ShadowsHullHelper = require(script.Parent:WaitForChild("ShadowsHullHelper"))
const PrecomputeHelper = require(script.Parent:WaitForChild("ShadowsPrecomputeHelper"))

-- Settings --
const SHADOW_STRENGTH = 0.85 :: number
const SHADOW_DISTANCE = 90 :: number
const DISTANCE_SQ = SHADOW_DISTANCE * SHADOW_DISTANCE :: number
const MIN_CASTER_HEIGHT = 1.2 :: number
const MAX_CASTER_FOOTPRINT = 150 :: number
const SURFACE_LIFT = 0.05 :: number
const DEPTH_BIAS_BASE = 0.04 :: number
const DEPTH_BIAS_PER_STUD = 0.003 :: number
const NEAR_CLIP = RenderConfig.RenderNearClip :: number
const FAR_CLIP = RenderConfig.RenderFarClip :: number

const POSITION_STRIDE = EcsConfigs.PositionStride :: number
const SIZE_STRIDE = EcsConfigs.SizeStride :: number
const DIRECTION_STRIDE = EcsConfigs.DirectionStride :: number
const SETTINGS_STRIDE = EcsConfigs.SettingsStride :: number
const RENDER_MASK = SettingsComponent.RenderMask :: number
const SHAPE_ID_BIT_OFFSET = SettingsComponent.ShapeIdBitOffset :: number
const MAX_SHAPE_ID = SettingsComponent.MaxShapeId :: number
const AMBIENT_LIGHT = RenderConfig.AmbientLight :: number
const DIFFUSE_LIGHT = 1 - AMBIENT_LIGHT :: number

type Slot = PrecomputeHelper.Slot
type Entry = PrecomputeHelper.Entry

-- Variables --
local ShadowsMath = {}

-- Functions --

--[=[
	Returns whether `(SX, SY, SZ)` at `DirOff` qualifies as a shadow-casting volume.
]=]
function ShadowsMath.IsValidCasterExtent(SX: number, SY: number, SZ: number, DirBuf: buffer, DirOff: number): boolean
	if SX <= 0 or SY <= 0 or SZ <= 0 or math.max(SX, SY, SZ) < MIN_CASTER_HEIGHT then
		return false
	end
	const ExtY = math.abs(buffer.readf32(DirBuf, DirOff + 4)) * SX
		+ math.abs(buffer.readf32(DirBuf, DirOff + 16)) * SY
		+ math.abs(buffer.readf32(DirBuf, DirOff + 28)) * SZ
	const ExtX = math.abs(buffer.readf32(DirBuf, DirOff)) * SX
		+ math.abs(buffer.readf32(DirBuf, DirOff + 12)) * SY
		+ math.abs(buffer.readf32(DirBuf, DirOff + 24)) * SZ
	const ExtZ = math.abs(buffer.readf32(DirBuf, DirOff + 8)) * SX
		+ math.abs(buffer.readf32(DirBuf, DirOff + 20)) * SY
		+ math.abs(buffer.readf32(DirBuf, DirOff + 32)) * SZ
	return ExtY >= MIN_CASTER_HEIGHT and ExtX <= MAX_CASTER_FOOTPRINT and ExtZ <= MAX_CASTER_FOOTPRINT
end

--[=[
	Checks whether caster `Idx` moved or resized, using `VersionBuffer` as an $O(1)$ single-read fast path.
]=]
function ShadowsMath.HasEntryMoved(E: Entry, Storage: EcsTypes.EcsStorageTable, Idx: number): boolean
	if E.New then
		return true
	end
	const VerBuf = Storage.VersionBuffer :: buffer?
	local CurVer = -1 :: number
	if VerBuf ~= nil then
		CurVer = buffer.readu32(VerBuf, Idx * 4)
		if E.LastVersion >= 0 and CurVer == E.LastVersion then
			return false
		end
	end

	const PosOff, SizeOff, DirOff = Idx * POSITION_STRIDE, Idx * SIZE_STRIDE, Idx * DIRECTION_STRIDE
	const PosBuf, SizeBuf, DirBuf = Storage.Position, Storage.Size, Storage.Direction
	const Moved = E.PX ~= buffer.readf32(PosBuf, PosOff)
		or E.PY ~= buffer.readf32(PosBuf, PosOff + 4)
		or E.PZ ~= buffer.readf32(PosBuf, PosOff + 8)
		or E.SX ~= buffer.readf32(SizeBuf, SizeOff)
		or E.SY ~= buffer.readf32(SizeBuf, SizeOff + 4)
		or E.SZ ~= buffer.readf32(SizeBuf, SizeOff + 8)
		or E.RX ~= buffer.readf32(DirBuf, DirOff)
		or E.RY ~= buffer.readf32(DirBuf, DirOff + 4)
		or E.RZ ~= buffer.readf32(DirBuf, DirOff + 8)
		or E.UY ~= buffer.readf32(DirBuf, DirOff + 16)
		or E.FX ~= buffer.readf32(DirBuf, DirOff + 24)
		or E.FZ ~= buffer.readf32(DirBuf, DirOff + 32)
	if not Moved and CurVer >= 0 then
		E.LastVersion = CurVer
	end
	return Moved
end

--[=[
	Loads transform, half-size, and local vertices for `Idx` into `Ctx`.
]=]
function ShadowsMath.PopulateCasterContext(
	Ctx: ShadowsHullHelper.CasterContext,
	Storage: EcsTypes.EcsStorageTable,
	Idx: number
): boolean
	const Settings = buffer.readu32(Storage.Settings, Idx * SETTINGS_STRIDE)
	if bit32.band(Settings, RENDER_MASK) ~= RENDER_MASK then
		return false
	end
	const PosOff, SizeOff, DirOff = Idx * POSITION_STRIDE, Idx * SIZE_STRIDE, Idx * DIRECTION_STRIDE
	const PosBuf, SizeBuf, DirBuf = Storage.Position, Storage.Size, Storage.Direction
	const SX, SY, SZ =
		buffer.readf32(SizeBuf, SizeOff), buffer.readf32(SizeBuf, SizeOff + 4), buffer.readf32(SizeBuf, SizeOff + 8)
	if not ShadowsMath.IsValidCasterExtent(SX, SY, SZ, DirBuf, DirOff) then
		return false
	end

	Ctx.X, Ctx.Y, Ctx.Z =
		buffer.readf32(PosBuf, PosOff), buffer.readf32(PosBuf, PosOff + 4), buffer.readf32(PosBuf, PosOff + 8)
	Ctx.HX, Ctx.HY, Ctx.HZ = SX * 0.5, SY * 0.5, SZ * 0.5
	Ctx.RX, Ctx.RY, Ctx.RZ =
		buffer.readf32(DirBuf, DirOff), buffer.readf32(DirBuf, DirOff + 4), buffer.readf32(DirBuf, DirOff + 8)
	Ctx.UX, Ctx.UY, Ctx.UZ =
		buffer.readf32(DirBuf, DirOff + 12), buffer.readf32(DirBuf, DirOff + 16), buffer.readf32(DirBuf, DirOff + 20)
	Ctx.FX, Ctx.FY, Ctx.FZ =
		buffer.readf32(DirBuf, DirOff + 24), buffer.readf32(DirBuf, DirOff + 28), buffer.readf32(DirBuf, DirOff + 32)
	const Shape = VerticeFile.ShapeData[bit32.band(bit32.rshift(Settings, SHAPE_ID_BIT_OFFSET), MAX_SHAPE_ID)]
		or VerticeFile.ShapeData[0]
	Ctx.Verts, Ctx.VertCount = Shape.LocalVertices, Shape.VertexCount
	return true
end

--[=[
	Collects up to `MaxCasters` visible shadow-casting entity indices within `SHADOW_DISTANCE`.
]=]
function ShadowsMath.CollectVisibleCasters(
	CullBvh: EntityBvh.EntityBvh,
	Storage: EcsTypes.EcsStorageTable,
	VisibleCount: number,
	CamPos: vector,
	CasterList: { number },
	MaxCasters: number
): number
	local Collected = 0 :: number
	const Visible, PosBuf, SizeBuf, DirBuf = CullBvh.Visible, Storage.Position, Storage.Size, Storage.Direction
	for K = 0, VisibleCount - 1 do
		const Idx = buffer.readu32(Visible, K * 4)
		const PosOff = Idx * POSITION_STRIDE
		const DX = buffer.readf32(PosBuf, PosOff) - CamPos.x
		const DY = buffer.readf32(PosBuf, PosOff + 4) - CamPos.y
		const DZ = buffer.readf32(PosBuf, PosOff + 8) - CamPos.z
		if DX * DX + DY * DY + DZ * DZ > DISTANCE_SQ then
			continue
		end
		const SizeOff = Idx * SIZE_STRIDE
		if
			not ShadowsMath.IsValidCasterExtent(
				buffer.readf32(SizeBuf, SizeOff),
				buffer.readf32(SizeBuf, SizeOff + 4),
				buffer.readf32(SizeBuf, SizeOff + 8),
				DirBuf,
				Idx * DIRECTION_STRIDE
			)
		then
			continue
		end
		Collected += 1
		CasterList[Collected] = Idx
		if Collected >= MaxCasters then
			break
		end
	end
	return Collected
end

--[=[
	Computes darkened shadow surface illumination from `SunY`.
]=]
function ShadowsMath.ComputeIllumination(SunY: number): number
	return AMBIENT_LIGHT + DIFFUSE_LIGHT * SunY * (1 - SHADOW_STRENGTH)
end

--[=[
	Projects and emits a convex ground shadow polygon, bypassing clipping when fully inside the guard band.
]=]
function ShadowsMath.EmitShadowPolygon(
	S: Slot,
	Pts: buffer,
	Count: number,
	Cam: StageHelper.CameraFrame,
	Scratch: StageHelper.StageScratch,
	Out: StageHelper.StageOutput,
	Packed: number
)
	if Out.UntexCount >= Out.MaxUntex then
		return
	end
	const Verts = Scratch.ScreenVertices
	const CamPos, CamRight, CamUp, CamLook = Cam.Pos, Cam.Right, Cam.Up, Cam.Look
	const GuardX, GuardY = Cam.GuardBandX, Cam.GuardBandY
	const PlaneA, PlaneBX, PlaneBZ = S.PlaneA, S.PlaneBX, S.PlaneBZ

	local AllInside = true :: boolean
	local AllBehind, AllFar = true :: boolean, true :: boolean
	local AllLeft, AllRight, AllBottom, AllTop = true :: boolean, true :: boolean, true :: boolean, true :: boolean
	for I = 0, Count - 1 do
		const WX, WZ = buffer.readf32(Pts, I * 8), buffer.readf32(Pts, I * 8 + 4)
		const WY = PlaneA + PlaneBX * WX + PlaneBZ * WZ + SURFACE_LIFT
		const Rel = vector.create(WX - CamPos.x, WY - CamPos.y, WZ - CamPos.z)
		const CamZ = vector.dot(Rel, CamLook) :: number
		const Pull = 1 - DEPTH_BIAS_BASE / math.max(CamZ, 1) - DEPTH_BIAS_PER_STUD :: number
		const CX = vector.dot(Rel, CamRight) * Pull :: number
		const CY = vector.dot(Rel, CamUp) * Pull :: number
		const CZ = CamZ * Pull :: number
		const Off = I * 12 :: number
		buffer.writef32(Verts, Off, CX)
		buffer.writef32(Verts, Off + 4, CY)
		buffer.writef32(Verts, Off + 8, CZ)
		const BoundX, BoundY = CZ * GuardX, CZ * GuardY
		if CZ >= NEAR_CLIP then AllBehind = false end
		if CZ <= FAR_CLIP then AllFar = false end
		if CX >= -BoundX then AllLeft = false end
		if CX <= BoundX then AllRight = false end
		if CY >= -BoundY then AllBottom = false end
		if CY <= BoundY then AllTop = false end
		if AllInside then
			AllInside = CZ >= NEAR_CLIP and CZ <= FAR_CLIP and math.abs(CX) <= BoundX and math.abs(CY) <= BoundY
		end
	end
	if AllBehind or AllFar or AllLeft or AllRight or AllBottom or AllTop then
		return
	end
	const ResolvedColor = if Packed >= 0x01000000
		then Packed
		else RenderEmitHelper.PackLitColor(S.ColR, S.ColG, S.ColB, Packed) :: number

	if AllInside then
		const Focal, HalfW, HalfH = Cam.FocalLength, Cam.HalfWidth, Cam.HalfHeight
		const MaxW, MaxH = Cam.Width - 1, Cam.Height - 1
		const IZ0 = 1 / buffer.readf32(Verts, 8) :: number
		const Sc0 = IZ0 * Focal :: number
		const X0 = math.floor(buffer.readf32(Verts, 0) * Sc0 + HalfW) :: number
		const Y0 = math.floor(-buffer.readf32(Verts, 4) * Sc0 + HalfH) :: number

		local PrevIZ = 1 / buffer.readf32(Verts, 20) :: number
		const Sc1 = PrevIZ * Focal :: number
		local PrevX = math.floor(buffer.readf32(Verts, 12) * Sc1 + HalfW) :: number
		local PrevY = math.floor(-buffer.readf32(Verts, 16) * Sc1 + HalfH) :: number

		for K = 2, Count - 1 do
			const Off = K * 12 :: number
			const CurIZ = 1 / buffer.readf32(Verts, Off + 8) :: number
			const Sc = CurIZ * Focal :: number
			const CurX = math.floor(buffer.readf32(Verts, Off) * Sc + HalfW) :: number
			const CurY = math.floor(-buffer.readf32(Verts, Off + 4) * Sc + HalfH) :: number
			RenderEmitHelper.EmitUntexTriangle(Out, MaxW, MaxH, X0, Y0, IZ0, PrevX, PrevY, PrevIZ, CurX, CurY, CurIZ, ResolvedColor)
			PrevX, PrevY, PrevIZ = CurX, CurY, CurIZ
		end
		return
	end

	for I = 2, Count - 1, 2 do
		StageHelper.SubmitClippedFace(
			Scratch, Cam, Out, 0, (I - 1) * 12, I * 12, if I + 2 <= Count then (I + 1) * 12 else -1, 1, 1, ResolvedColor, 0
		)
	end
end

return ShadowsMath
