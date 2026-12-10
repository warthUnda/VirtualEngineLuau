--!strict
--!optimize 2

--[=[
	@class ShadowsMath
	Planar shadow caster filtering, O(1) per-slot bounding-sphere frustum culling,
	linear camera-space depth biasing, and single-pass whole-polygon clipping/emission.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const ConfigsFolder = SharedFolder:WaitForChild("Configs")
const SystemsFolder = SharedFolder:WaitForChild("Systems")
const SharedRenderRoot = SystemsFolder:WaitForChild("Render")
const RenderRoot = script.Parent.Parent

-- Libraries --
const RenderConfig = require(ConfigsFolder:WaitForChild("RenderConfig"))
const EcsConfigs = require(ConfigsFolder:WaitForChild("EcsConfigs"))
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const SettingsComponent = require(SystemsFolder:WaitForChild("Ecs"))
const EntityBvh = require(SharedRenderRoot:WaitForChild("Culling"):WaitForChild("EntityBvh"))
const VerticeFile =
	require(SharedRenderRoot:WaitForChild("Geometry"):WaitForChild("Vertice"):WaitForChild("VerticeFile"))
const PolygonMath = require(RenderRoot:WaitForChild("Geometry"):WaitForChild("Polygon"):WaitForChild("PolygonMath"))
const RenderEmitHelper =
	require(RenderRoot:WaitForChild("Geometry"):WaitForChild("RenderStage"):WaitForChild("RenderEmitHelper"))
const StageHelper =
	require(RenderRoot:WaitForChild("Geometry"):WaitForChild("RenderStage"):WaitForChild("RenderEntityStageHelper"))
const ShadowsHullHelper = require(script.Parent:WaitForChild("ShadowsHullHelper"))
const PrecomputeHelper = require(script.Parent:WaitForChild("ShadowsPrecomputeHelper"))

-- Configs --
const SHADOW_STRENGTH = 0.85 :: number
const SHADOW_DISTANCE = RenderConfig.ShadowDistance :: number
const DISTANCE_SQ = SHADOW_DISTANCE * SHADOW_DISTANCE :: number
const MIN_CASTER_HEIGHT = 1.2 :: number
const MAX_CASTER_FOOTPRINT = 150 :: number
const SURFACE_LIFT = 0.06 :: number
const SHADOW_PULL = 0.985 :: number
const SHADOW_INV_Z_BIAS = 0.0012 :: number
const NEAR_CLIP = RenderConfig.RenderNearClip :: number
const FAR_CLIP = RenderConfig.RenderFarClip :: number

const POSITION_STRIDE = EcsConfigs.PositionStride :: number
const SIZE_STRIDE = EcsConfigs.SizeStride :: number
const DIRECTION_STRIDE = EcsConfigs.DirectionStride :: number
const SETTINGS_STRIDE = EcsConfigs.SettingsStride :: number
const RENDER_MASK = SettingsComponent.RenderMask :: number
const CAST_SHADOW_MASK = SettingsComponent.CastShadowMask :: number
const CASTER_REQUIRED_MASK = bit32.bor(RENDER_MASK, CAST_SHADOW_MASK) :: number
const SHAPE_ID_BIT_OFFSET = SettingsComponent.ShapeIdBitOffset :: number
const MAX_SHAPE_ID = SettingsComponent.MaxShapeId :: number
const IS_AABB_MASK = SettingsComponent.IsAabbMask :: number
const AMBIENT_LIGHT = RenderConfig.AmbientLight :: number
const DIFFUSE_LIGHT = 1 - AMBIENT_LIGHT :: number

type Slot = PrecomputeHelper.Slot
type Entry = PrecomputeHelper.Entry

-- Buffers
const ShadowClipA = buffer.create(64 * 12) :: buffer
const ShadowClipB = buffer.create(64 * 12) :: buffer

-- Tables --
const CasterDistSq: { number } = table.create(RenderConfig.ShadowMaxCasters, 0)
local ShadowsMath = {}

-- Local Functions --
local function EmitConvexCamPoly(
	VertsBuf: buffer, VertCount: number, Cam: StageHelper.CameraFrame, Out: StageHelper.StageOutput, ResolvedColor: number
)
	if VertCount < 3 then
		return
	end
	const Focal: number, HalfW: number, HalfH: number = Cam.FocalLength, Cam.HalfWidth, Cam.HalfHeight
	const MaxW: number, MaxH: number = Cam.Width - 1, Cam.Height - 1

	const RawIZ0 = (1 / buffer.readf32(VertsBuf, 8)) :: number
	const Sc0 = (RawIZ0 * Focal) :: number
	const X0 = math.floor(buffer.readf32(VertsBuf, 0) * Sc0 + HalfW) :: number
	const Y0 = math.floor(-buffer.readf32(VertsBuf, 4) * Sc0 + HalfH) :: number
	const IZ0 = (RawIZ0 + SHADOW_INV_Z_BIAS) :: number

	const RawIZ1 = (1 / buffer.readf32(VertsBuf, 20)) :: number
	const Sc1 = (RawIZ1 * Focal) :: number
	local PrevX = math.floor(buffer.readf32(VertsBuf, 12) * Sc1 + HalfW) :: number
	local PrevY = math.floor(-buffer.readf32(VertsBuf, 16) * Sc1 + HalfH) :: number
	local PrevIZ = (RawIZ1 + SHADOW_INV_Z_BIAS) :: number

	for K = 2, VertCount - 1 do
		const Off = (K * 12) :: number
		const RawIZ = (1 / buffer.readf32(VertsBuf, Off + 8)) :: number
		const Sc = (RawIZ * Focal) :: number
		const CurX = math.floor(buffer.readf32(VertsBuf, Off) * Sc + HalfW) :: number
		const CurY = math.floor(-buffer.readf32(VertsBuf, Off + 4) * Sc + HalfH) :: number
		const CurIZ = (RawIZ + SHADOW_INV_Z_BIAS) :: number
		if CurX ~= PrevX or CurY ~= PrevY then
			RenderEmitHelper.EmitUntexTriangle(
				Out, MaxW, MaxH, X0, Y0, IZ0, PrevX, PrevY, PrevIZ, CurX, CurY, CurIZ, ResolvedColor
			)
			PrevX, PrevY, PrevIZ = CurX, CurY, CurIZ
		end
	end
end

-- Functions --
-- ============================================================================
-- 1. CASTER EXTENT, DIRTY CHECK & VISIBILITY COLLECTION
-- ============================================================================

--[=[
	Returns whether `(SX, SY, SZ)` at `DirOff` qualifies as a shadow-casting volume.
	@param SX number -- Local X size.
	@param SY number -- Local Y size.
	@param SZ number -- Local Z size.
	@param DirBuf buffer -- Direction component buffer.
	@param DirOff number -- Byte offset into `DirBuf`.
	@return boolean -- True when within caster height and footprint bounds.
]=]
function ShadowsMath.IsValidCasterExtent(
	SX: number, SY: number, SZ: number, DirBuf: buffer, DirOff: number, IsAabb: boolean?
): boolean
	if SX <= 0 or SY <= 0 or SZ <= 0 or math.max(SX, SY, SZ) < MIN_CASTER_HEIGHT then
		return false
	end
	if IsAabb == true then
		return SY >= MIN_CASTER_HEIGHT and SX <= MAX_CASTER_FOOTPRINT and SZ <= MAX_CASTER_FOOTPRINT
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
	Checks whether caster `Idx` moved or resized, using `VersionBuffer` as an $O(1)$ fast path.
	@param E Entry -- Cached shadow entry.
	@param Storage EcsTypes.EcsStorageTable -- Source ECS storage table.
	@param Idx number -- 0-based entity index.
	@return boolean -- True when the caster requires re-baking.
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

	const PosOff: number, SizeOff: number = Idx * POSITION_STRIDE, Idx * SIZE_STRIDE
	const PosBuf: buffer, SizeBuf: buffer = Storage.Position, Storage.Size
	const IsAabb = bit32.btest(buffer.readu32(Storage.Settings, Idx * SETTINGS_STRIDE), IS_AABB_MASK)
	local Moved = E.PX ~= buffer.readf32(PosBuf, PosOff)
		or E.PY ~= buffer.readf32(PosBuf, PosOff + 4)
		or E.PZ ~= buffer.readf32(PosBuf, PosOff + 8)
		or E.SX ~= buffer.readf32(SizeBuf, SizeOff)
		or E.SY ~= buffer.readf32(SizeBuf, SizeOff + 4)
		or E.SZ ~= buffer.readf32(SizeBuf, SizeOff + 8)
		or (E.IsAabb == true) ~= IsAabb
	if not Moved and not IsAabb then
		const DirBuf: buffer, DirOff: number = Storage.Direction, Idx * DIRECTION_STRIDE
		Moved = E.RX ~= buffer.readf32(DirBuf, DirOff)
			or E.RY ~= buffer.readf32(DirBuf, DirOff + 4)
			or E.RZ ~= buffer.readf32(DirBuf, DirOff + 8)
			or E.UY ~= buffer.readf32(DirBuf, DirOff + 16)
			or E.FX ~= buffer.readf32(DirBuf, DirOff + 24)
			or E.FZ ~= buffer.readf32(DirBuf, DirOff + 32)
	end
	if not Moved and CurVer >= 0 then
		E.LastVersion = CurVer
	end
	return Moved
end

--[=[
	Loads transform, half-size, and local vertices for `Idx` into `Ctx`.
	@param Ctx ShadowsHullHelper.CasterContext -- Reusable caster context.
	@param Storage EcsTypes.EcsStorageTable -- Source ECS storage table.
	@param Idx number -- 0-based entity index.
	@return boolean -- True when `Idx` is a valid visible shadow caster.
]=]
function ShadowsMath.PopulateCasterContext(
	Ctx: ShadowsHullHelper.CasterContext, Storage: EcsTypes.EcsStorageTable, Idx: number
): boolean
	const Settings = buffer.readu32(Storage.Settings, Idx * SETTINGS_STRIDE)
	if bit32.band(Settings, CASTER_REQUIRED_MASK) ~= CASTER_REQUIRED_MASK then
		return false
	end
	const PosOff: number, SizeOff: number, DirOff: number =
		Idx * POSITION_STRIDE, Idx * SIZE_STRIDE, Idx * DIRECTION_STRIDE
	const PosBuf: buffer, SizeBuf: buffer, DirBuf: buffer = Storage.Position, Storage.Size, Storage.Direction
	const IsAabb = bit32.btest(Settings, IS_AABB_MASK)
	const SX: number, SY: number, SZ: number =
		buffer.readf32(SizeBuf, SizeOff), buffer.readf32(SizeBuf, SizeOff + 4), buffer.readf32(SizeBuf, SizeOff + 8)
	if not ShadowsMath.IsValidCasterExtent(SX, SY, SZ, DirBuf, DirOff, IsAabb) then
		return false
	end

	const ShapeId = bit32.band(bit32.rshift(Settings, SHAPE_ID_BIT_OFFSET), MAX_SHAPE_ID)
	Ctx.X, Ctx.Y, Ctx.Z =
		buffer.readf32(PosBuf, PosOff), buffer.readf32(PosBuf, PosOff + 4), buffer.readf32(PosBuf, PosOff + 8)
	Ctx.HX, Ctx.HY, Ctx.HZ = SX * 0.5, SY * 0.5, SZ * 0.5
	if IsAabb then
		Ctx.RX, Ctx.RY, Ctx.RZ = 1, 0, 0
		Ctx.UX, Ctx.UY, Ctx.UZ = 0, 1, 0
		Ctx.FX, Ctx.FY, Ctx.FZ = 0, 0, -1
	else
		Ctx.RX, Ctx.RY, Ctx.RZ =
			buffer.readf32(DirBuf, DirOff), buffer.readf32(DirBuf, DirOff + 4), buffer.readf32(DirBuf, DirOff + 8)
		Ctx.UX, Ctx.UY, Ctx.UZ =
			buffer.readf32(DirBuf, DirOff + 12), buffer.readf32(DirBuf, DirOff + 16), buffer.readf32(DirBuf, DirOff + 20)
		Ctx.FX, Ctx.FY, Ctx.FZ =
			buffer.readf32(DirBuf, DirOff + 24), buffer.readf32(DirBuf, DirOff + 28), buffer.readf32(DirBuf, DirOff + 32)
	end
	const Shape = VerticeFile.ShapeData[ShapeId] or VerticeFile.ShapeData[0]
	Ctx.Verts, Ctx.VertCount = Shape.LocalVertices, Shape.VertexCount
	Ctx.IsAabbCube = (IsAabb and ShapeId == 0)
	return true
end

--[=[
	Selects up to `MaxCasters` nearest shadow-casting entity indices within `SHADOW_DISTANCE`
	from a `u32` candidate buffer using deterministic distance + index tie-breaking.
	@param CandidateBuf buffer -- `u32` buffer of candidate 0-based entity indices.
	@param CandidateCount number -- Number of candidate indices in `CandidateBuf`.
	@param Storage EcsTypes.EcsStorageTable -- Source ECS storage table.
	@param CamPos vector -- World-space camera origin.
	@param CasterList { number } -- Reusable output array of 0-based caster indices.
	@param MaxCasters number -- Maximum number of casters to collect.
	@return number -- Collected caster count.
]=]
function ShadowsMath.CollectCastersFromBuffer(
	CandidateBuf: buffer,
	CandidateCount: number,
	Storage: EcsTypes.EcsStorageTable,
	CamPos: vector,
	CasterList: { number },
	MaxCasters: number
): number
	if CandidateCount <= 0 or MaxCasters <= 0 then
		return 0
	end
	local Collected: number, WorstSlot: number, WorstDistSq: number, WorstId: number = 0, 1, -1, -1
	const PosBuf: buffer, SizeBuf: buffer, DirBuf: buffer, SettingsBuf: buffer =
		Storage.Position, Storage.Size, Storage.Direction, Storage.Settings
	for K = 0, CandidateCount - 1 do
		const Idx = buffer.readu32(CandidateBuf, K * 4) :: number
		const Settings = buffer.readu32(SettingsBuf, Idx * SETTINGS_STRIDE) :: number
		if bit32.band(Settings, CASTER_REQUIRED_MASK) ~= CASTER_REQUIRED_MASK then
			continue
		end
		const PosOff = (Idx * POSITION_STRIDE) :: number
		const DX = (buffer.readf32(PosBuf, PosOff) - CamPos.x) :: number
		const DY = (buffer.readf32(PosBuf, PosOff + 4) - CamPos.y) :: number
		const DZ = (buffer.readf32(PosBuf, PosOff + 8) - CamPos.z) :: number
		const DistSq = (DX * DX + DY * DY + DZ * DZ) :: number
		if DistSq > DISTANCE_SQ then
			continue
		end
		if Collected >= MaxCasters and (DistSq > WorstDistSq or (DistSq == WorstDistSq and Idx >= WorstId)) then
			continue
		end
		const SizeOff = (Idx * SIZE_STRIDE) :: number
		if not ShadowsMath.IsValidCasterExtent(
			buffer.readf32(SizeBuf, SizeOff), buffer.readf32(SizeBuf, SizeOff + 4), buffer.readf32(SizeBuf, SizeOff + 8),
			DirBuf, Idx * DIRECTION_STRIDE, bit32.btest(Settings, IS_AABB_MASK)
		) then
			continue
		end
		if Collected < MaxCasters then
			Collected += 1
			CasterList[Collected], CasterDistSq[Collected] = Idx, DistSq
			if DistSq > WorstDistSq or (DistSq == WorstDistSq and Idx > WorstId) then
				WorstSlot, WorstDistSq, WorstId = Collected, DistSq, Idx
			end
		else
			CasterList[WorstSlot], CasterDistSq[WorstSlot] = Idx, DistSq
			local NextSlot: number, NextDistSq: number, NextId: number = 1, CasterDistSq[1], CasterList[1]
			for S = 2, MaxCasters do
				const SDist: number, SId: number = CasterDistSq[S], CasterList[S]
				if SDist > NextDistSq or (SDist == NextDistSq and SId > NextId) then
					NextSlot, NextDistSq, NextId = S, SDist, SId
				end
			end
			WorstSlot, WorstDistSq, WorstId = NextSlot, NextDistSq, NextId
		end
	end
	return Collected
end

--[=[
	Collects up to `MaxCasters` nearest visible shadow-casting entity indices within `SHADOW_DISTANCE`.
	@param CullBvh EntityBvh.EntityBvh -- Scene BVH with populated `Visible` buffer.
	@param Storage EcsTypes.EcsStorageTable -- Source ECS storage table.
	@param VisibleCount number -- Number of visible entities in `CullBvh.Visible`.
	@param CamPos vector -- World-space camera origin.
	@param CasterList { number } -- Reusable output array of 0-based caster indices.
	@param MaxCasters number -- Maximum number of casters to collect.
	@return number -- Collected caster count.
]=]
function ShadowsMath.CollectVisibleCasters(
	CullBvh: EntityBvh.EntityBvh, Storage: EcsTypes.EcsStorageTable,
	VisibleCount: number, CamPos: vector, CasterList: { number }, MaxCasters: number
): number
	return ShadowsMath.CollectCastersFromBuffer(CullBvh.Visible, VisibleCount, Storage, CamPos, CasterList, MaxCasters)
end

--[=[
	Computes darkened shadow surface illumination from `SunY`.
	@param SunY number -- Normalized light Y component.
	@return number -- Darkened scalar illumination factor.
]=]
function ShadowsMath.ComputeIllumination(SunY: number): number
	return AMBIENT_LIGHT + DIFFUSE_LIGHT * SunY * (1 - SHADOW_STRENGTH)
end

-- ============================================================================
-- 2. SINGLE-PASS SHADOW POLYGON CLIPPING & EMISSION
-- ============================================================================

--[=[
	Frustum-culls, linearly biases, clips in a single whole-polygon pass (zero internal
	T-junction seams), and emits a convex ground shadow polygon.
	@param S Slot -- Receiver slot with plane equation and cached bounding sphere.
	@param Pts buffer -- Contiguous `(X, Z)` `f32` polygon vertices.
	@param Count number -- Number of vertices in `Pts`.
	@param Cam StageHelper.CameraFrame -- Active camera frame.
	@param _Scratch StageHelper.StageScratch -- Unused legacy scratch parameter preserved for signature compatibility.
	@param Out StageHelper.StageOutput -- Target untextured triangle stream.
	@param Packed number -- Either pre-packed ABGR color (`>= 0x01000000`) or scalar illumination.
]=]
function ShadowsMath.EmitShadowPolygon(
	S: Slot, Pts: buffer, Count: number, Cam: StageHelper.CameraFrame,
	_Scratch: StageHelper.StageScratch, Out: StageHelper.StageOutput, Packed: number
)
	if Count < 3 then
		return
	end
	const CamPos: vector, CamRight: vector, CamUp: vector, CamLook: vector = Cam.Pos, Cam.Right, Cam.Up, Cam.Look
	const GuardX: number, GuardY: number = Cam.GuardBandX, Cam.GuardBandY

	-- O(1) bounding-sphere frustum early-out before transforming polygon vertices
	const BoundR = S.BoundRadius :: number?
	if BoundR ~= nil and BoundR > 0 then
		const BRel = vector.create(S.BoundX - CamPos.x, S.BoundY - CamPos.y, S.BoundZ - CamPos.z)
		const BCZ = vector.dot(BRel, CamLook) :: number
		if BCZ + BoundR < NEAR_CLIP or BCZ - BoundR > FAR_CLIP then
			return
		end
		const ClampedZ = math.max(BCZ + BoundR, NEAR_CLIP) :: number
		if math.abs(vector.dot(BRel, CamRight)) - BoundR > ClampedZ * GuardX then
			return
		end
		if math.abs(vector.dot(BRel, CamUp)) - BoundR > ClampedZ * GuardY then
			return
		end
	end

	const PlaneA: number, PlaneBX: number, PlaneBZ: number = S.PlaneA, S.PlaneBX, S.PlaneBZ
	local AndMask: number, UnionMask: number = 0x3F, 0
	for I = 0, Count - 1 do
		const WX: number, WZ: number = buffer.readf32(Pts, I * 8), buffer.readf32(Pts, I * 8 + 4)
		const WY = PlaneA + PlaneBX * WX + PlaneBZ * WZ + SURFACE_LIFT
		const Rel = vector.create(WX - CamPos.x, WY - CamPos.y, WZ - CamPos.z)
		const CX = (vector.dot(Rel, CamRight) * SHADOW_PULL) :: number
		const CY = (vector.dot(Rel, CamUp) * SHADOW_PULL) :: number
		const CZ = (vector.dot(Rel, CamLook) * SHADOW_PULL) :: number
		const Off = (I * 12) :: number
		buffer.writef32(ShadowClipA, Off, CX)
		buffer.writef32(ShadowClipA, Off + 4, CY)
		buffer.writef32(ShadowClipA, Off + 8, CZ)
		const Code = PolygonMath.ComputeOutcode(CX, CY, CZ, GuardX, GuardY) :: number
		AndMask = bit32.band(AndMask, Code)
		UnionMask = bit32.bor(UnionMask, Code)
	end
	if AndMask ~= 0 then
		return
	end

	const ResolvedColor = (if Packed >= 0x01000000
		then Packed
		else RenderEmitHelper.PackLitColor(S.ColR, S.ColG, S.ColB, Packed)) :: number

	if UnionMask == 0 then
		EmitConvexCamPoly(ShadowClipA, Count, Cam, Out, ResolvedColor)
		return
	end

	-- Single-pass whole-polygon frustum clipping eliminates internal quad-split cracks
	local Src: buffer, Dst: buffer, CurCount: number = ShadowClipA, ShadowClipB, Count
	if bit32.btest(UnionMask, 1) then
		CurCount = PolygonMath.ClipPlaneXYZ(Src, CurCount, Dst, 1, NEAR_CLIP)
		if CurCount < 3 then
			return
		end
		Src, Dst = Dst, Src
	end
	if bit32.btest(UnionMask, 2) then
		CurCount = PolygonMath.ClipPlaneXYZ(Src, CurCount, Dst, 2, FAR_CLIP)
		if CurCount < 3 then
			return
		end
		Src, Dst = Dst, Src
	end
	if bit32.btest(UnionMask, 4) then
		CurCount = PolygonMath.ClipPlaneXYZ(Src, CurCount, Dst, 3, GuardX)
		if CurCount < 3 then
			return
		end
		Src, Dst = Dst, Src
	end
	if bit32.btest(UnionMask, 8) then
		CurCount = PolygonMath.ClipPlaneXYZ(Src, CurCount, Dst, 4, GuardX)
		if CurCount < 3 then
			return
		end
		Src, Dst = Dst, Src
	end
	if bit32.btest(UnionMask, 16) then
		CurCount = PolygonMath.ClipPlaneXYZ(Src, CurCount, Dst, 5, GuardY)
		if CurCount < 3 then
			return
		end
		Src, Dst = Dst, Src
	end
	if bit32.btest(UnionMask, 32) then
		CurCount = PolygonMath.ClipPlaneXYZ(Src, CurCount, Dst, 6, GuardY)
		if CurCount < 3 then
			return
		end
		Src, Dst = Dst, Src
	end
	EmitConvexCamPoly(Src, CurCount, Cam, Out, ResolvedColor)
end

return ShadowsMath
