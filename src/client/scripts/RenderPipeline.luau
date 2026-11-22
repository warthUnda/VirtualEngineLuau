--!strict
--!native
--!optimize 2

--[=[
	@class RenderPipeline
	Complete, self-contained single-file software renderer containing the entire
	pipeline in one `step()` function:
	  0. Lazy unit primitive meshes (Cube, Sphere, Cylinder, Triangle/Wedge, Plane)
	  1. Framebuffer, camera basis, projection & frustum setup
	  2. Visible-entity flat 32-byte Render BVH (build, lazy dynamic demotion, 6-plane AABB frustum traversal)
	  3. Dominant foreground occluder prepass
	  4. Frustum & occluder candidate filtering
	  5. Massive Cube/Plane frustum subdivision (without mutating Storage)
	  6. Front-to-back ascending depth sort (iterative median-of-three Quicksort + insertion sort)
	  7. Dual-stream (32B untextured / 64B textured) staging: Cube 14-op fast path, OBB AllInside fast path,
	     flat Lambertian lighting, 6-bit outcode-masked Sutherland-Hodgman polygon clipping
	  8. 2D 32x32 L1 tile binning with multi-tile corner edge-reject culling
	  9. Conservative Tile Hi-Z, lazy tile/Z clear, FullCover/SkipZTest/SkipZWrite hoisting,
	     16-slot L1 pre-shaded texture ring cache, and adaptive 16px/8px perspective-correct spans
	 10. Optional EditableImage:WritePixelsBuffer upload
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Libraries --
const SystemsConfigs = require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("SystemsConfigs"))

-- ============================================================================
-- 1. CONFIGURATION CONSTANTS
-- ============================================================================

const MAX_ENTITIES = (SystemsConfigs.ECSMaxEntities or 8192) :: number
const COMPONENT_STRIDE = (SystemsConfigs.ECSComponentStride or 12) :: number
const DIRECTION_STRIDE = (SystemsConfigs.ECSDirectionStride or 36) :: number
const VISUAL_STRIDE = (SystemsConfigs.ECSVisualStride or 4) :: number
const PROPERTIES_STRIDE = (SystemsConfigs.ECSPropertiesStride or 4) :: number

const DEFAULT_WIDTH = (SystemsConfigs.RenderWidth or 1000) :: number
const DEFAULT_HEIGHT = (SystemsConfigs.RenderHeight or 1000) :: number
const DEFAULT_FOV = (SystemsConfigs.DefaultCameraFOV or 70) :: number
const DEFAULT_TEX_SIZE = (SystemsConfigs.TextureSize or 64) :: number
const TEXTURE_STUDS_PER_TILE = (SystemsConfigs.TextureStudsPerTile or 0) :: number
const INV_TEXTURE_STUDS_PER_TILE = if TEXTURE_STUDS_PER_TILE > 0 then 1 / TEXTURE_STUDS_PER_TILE else 0 :: number

const TILE_SIZE = (SystemsConfigs.RasterTileSize or 32) :: number
const TILE_MAX_DELTA = TILE_SIZE - 1 :: number
const UNTEX_STRIDE = (SystemsConfigs.UntexturedBufferLayoutSize or 32) :: number
const TEX_STRIDE = (SystemsConfigs.RenderBufferLayoutSize or 64) :: number

const NEAR_CLIP = (SystemsConfigs.RenderNearClip or 0.4) :: number
const FAR_CLIP = (SystemsConfigs.RenderFarClip or 200) :: number
const GUARD_BAND_SCALE = (SystemsConfigs.GuardBandScale or 1.25) :: number
const MIN_TRIANGLE_AREA = (SystemsConfigs.MinTriangleArea or 0.5) :: number

const CULL_PADDING = (SystemsConfigs.CullingPaddingAmount or 1.03) :: number
const CULL_BASE_TAN_Y = (SystemsConfigs.CullingBaseTanY or 0.7002) * CULL_PADDING :: number
const CULL_BASE_BACK_PAD = (SystemsConfigs.CullingBaseBackPadding or 3.5) * CULL_PADDING :: number
const CULL_RADIUS_FACTOR = (SystemsConfigs.CullingRadiusPaddingFactor or 0.35) * CULL_PADDING :: number
const OCCLUDER_INSCRIBED_FACTOR = (SystemsConfigs.OccluderInscribedRadiusFactor or 0.32) :: number
const OCCLUDER_MIN_PROJ_RADIUS = (SystemsConfigs.OccluderMinProjectedRadius or 0.26) :: number

const SUN_DIR_V3 = (SystemsConfigs.SunDirection or Vector3.new(-0.4, 0.85, -0.35).Unit) :: Vector3
const SUN_VEC = vector.create(SUN_DIR_V3.X, SUN_DIR_V3.Y, SUN_DIR_V3.Z)
const AMBIENT_LIGHT = (SystemsConfigs.AmbientLight or 0.3) :: number
const DIFFUSE_LIGHT = 1 - AMBIENT_LIGHT :: number

const CLEAR_R = (SystemsConfigs.ClearColorR or 15) :: number
const CLEAR_G = (SystemsConfigs.ClearColorG or 15) :: number
const CLEAR_B = (SystemsConfigs.ClearColorB or 20) :: number
const PACKED_CLEAR_COLOR = bit32.bor(CLEAR_R, bit32.lshift(CLEAR_G, 8), bit32.lshift(CLEAR_B, 16), 0xFF000000) :: number

const FLAG_IS_VISIBLE = bit32.lshift(1, 2) :: number
const FLAG_ANCHORED = bit32.lshift(1, 3) :: number
const FLAG_HAS_DYNAMIC_ID = bit32.lshift(1, 4) :: number

const BVH_NODE_STRIDE = 32 :: number
const BVH_BOUNDS_STRIDE = 24 :: number
const BVH_STACK_CAP = (SystemsConfigs.BVHStackCapacity or 128) :: number
const BVH_SAFE_DEPTH = math.max(16, BVH_STACK_CAP - 16) :: number

const VIRTUAL_SUB_BIT = 0x80000000 :: number
const SUB_INDEX_MASK = 0x7FFFFFFF :: number
const PLANE_MAX_AXIS_SPLITS = 6 :: number
const PLANE_TRIGGER_MULT = 3.0 :: number
const CUBE_MAX_AXIS_SPLITS = 2 :: number
const CUBE_TRIGGER_MULT = 12.0 :: number
const AXIS_SPLIT_MULT = 1.5 :: number

const INSERTION_SORT_THRESHOLD = 20 :: number
const TEXTURED_FLAG_BIT = 0x80000000 :: number
const OFFSET_VALUE_MASK = 0x7FFFFFFF :: number
const MAX_BIN_ENTRIES = 262144 :: number
const TEX_CACHE_SLOTS = 16 :: number

const PLANE_NEAR = vector.create(0, 0, 1)
const PLANE_FAR = vector.create(0, 0, -1)

-- ============================================================================
-- 2. EXPORTED TYPES & PERSISTENT ZERO-ALLOCATION PIPELINE STATE
-- ============================================================================

export type ShapeFace = {
	V0Off: number,
	V1Off: number,
	V2Off: number,
	V3Off: number,
	Normal: vector,
	PointOnFace: vector,
	UAxisIndex: number,
	VAxisIndex: number,
}

export type ShapeMesh = {
	ShapeId: number,
	Name: string,
	IsAxisAligned: boolean,
	VertexCount: number,
	LocalVertices: { vector },
	Faces: { ShapeFace },
}

export type StepResult = {
	VisibleEntityCount: number,
	UntexturedTriangleCount: number,
	TexturedTriangleCount: number,
	StagedTriangleCount: number,
	PixelBuffer: buffer,
	Width: number,
	Height: number,
}

local State = {
	-- Lazy-initialized unit meshes
	MeshesReady = false,
	Meshes = {} :: { [number]: ShapeMesh },

	-- Per-frame shared scalars (keeps step() register pressure well under Luau's 200-local limit)
	Frame = {
		ActiveW = 0,
		ActiveH = 0,
		ActiveFOV = DEFAULT_FOV,
		ActiveTexSize = DEFAULT_TEX_SIZE,
		RowStride = 0,
		TotalBytes = 0,
		TilesX = 0,
		TilesY = 0,
		TotalTiles = 0,
		CamPos = vector.zero,
		CamRight = vector.create(1, 0, 0),
		CamUp = vector.create(0, 1, 0),
		CamLook = vector.create(0, 0, -1),
		FocalLength = 0,
		GuardBandX = 0,
		GuardBandY = 0,
		PlaneLeft = vector.create(1, 0, 1),
		PlaneRight = vector.create(-1, 0, 1),
		PlaneBottom = vector.create(0, 1, 1),
		PlaneTop = vector.create(0, -1, 1),
		CullTanX = 0,
		CullTanY = 0,
		CullOrig = vector.zero,
		EntityCount = 0,
		ActiveEntityCount = 0,
		CandidateCount = 0,
		VisibleCount = 0,
		NeedsSort = false,
		UntexCount = 0,
		TexCount = 0,
		BinCursor = 0,
		OccHas = false,
		OccFarZ = 0,
		OccMinX = 0,
		OccMaxX = 0,
		OccMinY = 0,
		OccMaxY = 0,
	},

	-- Framebuffer state
	Width = 0,
	Height = 0,
	PixelBuffer = buffer.create(0),
	ClearStripTemplate = buffer.create(0),

	-- Render BVH state
	BvhCap = MAX_ENTITIES,
	BvhStorage = nil :: any,
	BvhLastEntityCount = -1,
	BvhLastActiveCount = -1,
	BvhAllocatedBytes = 0,
	BvhDynamicCount = 0,
	BvhNodes = buffer.create(MAX_ENTITIES * 2 * BVH_NODE_STRIDE),
	BvhItemBounds = buffer.create(MAX_ENTITIES * BVH_BOUNDS_STRIDE),
	BvhItemIndices = buffer.create(MAX_ENTITIES * 4),
	BvhDynamicIds = buffer.create(MAX_ENTITIES * 4),
	BvhStaticMember = buffer.create(MAX_ENTITIES + 1),
	BvhBuildStack = buffer.create(BVH_STACK_CAP * 16),
	BvhQueryStack = buffer.create(BVH_STACK_CAP * 4),

	-- Culling, subdivision & sort scratch buffers
	CandCap = MAX_ENTITIES,
	CandidateIds = buffer.create(MAX_ENTITIES * 4),
	VisibleIds = buffer.create(MAX_ENTITIES * 4),
	VisibleDepths = buffer.create(MAX_ENTITIES * 4),
	SortStack = buffer.create(64 * 8),

	-- Massive-part subdivision state
	SubLastEntityCount = -1,
	SubLastActiveCount = -1,
	SubMeanSize = 8,
	SubPositions = buffer.create(MAX_ENTITIES * COMPONENT_STRIDE),
	SubSizes = buffer.create(MAX_ENTITIES * COMPONENT_STRIDE),
	SubParentIds = buffer.create(MAX_ENTITIES * 4),
	MassiveDepths = buffer.create(MAX_ENTITIES * 4),

	-- Geometry staging scratch & dual triangle streams
	CameraVerts = buffer.create(64 * 12),
	ProjShapeVerts = buffer.create(64 * 12),
	ClipBufA = buffer.create(16 * 24),
	ClipBufB = buffer.create(16 * 24),
	ProjPolyVerts = buffer.create(16 * 24),
	UntexCap = 65536,
	UntexTris = buffer.create(65536 * UNTEX_STRIDE),
	TexCap = 65536,
	TexTris = buffer.create(65536 * TEX_STRIDE),

	-- 32x32 L1 tile binning & rasterization buffers
	TilePixelBuf = buffer.create(TILE_SIZE * TILE_SIZE * 4),
	TileZBuf = buffer.create(TILE_SIZE * TILE_SIZE * 4),
	TileClearTemplate = buffer.create(TILE_SIZE * TILE_SIZE * 4),
	TileCap = math.ceil(DEFAULT_WIDTH / TILE_SIZE) * math.ceil(DEFAULT_HEIGHT / TILE_SIZE),
	TileHead = buffer.create(math.ceil(DEFAULT_WIDTH / TILE_SIZE) * math.ceil(DEFAULT_HEIGHT / TILE_SIZE) * 4),
	TileTail = buffer.create(math.ceil(DEFAULT_WIDTH / TILE_SIZE) * math.ceil(DEFAULT_HEIGHT / TILE_SIZE) * 4),
	BinTriRef = buffer.create(MAX_BIN_ENTRIES * 4),
	BinNext = buffer.create(MAX_BIN_ENTRIES * 4),
	InvStepsLUT = buffer.create(16 * 8),

	-- 16-slot L1 pre-shaded texture ring cache
	TexCacheNextEvict = 1,
	TexCacheLastHit = 1,
	TexCacheSrc = table.create(TEX_CACHE_SLOTS) :: { buffer? },
	TexCacheKey = table.create(TEX_CACHE_SLOTS, -1) :: { number },
	TexCacheLen = table.create(TEX_CACHE_SLOTS, 0) :: { number },
	TexCacheOut = table.create(TEX_CACHE_SLOTS) :: { buffer },
}

for clearIdx = 0, TILE_SIZE * TILE_SIZE * 4 - 4, 4 do
	buffer.writeu32(State.TileClearTemplate, clearIdx, PACKED_CLEAR_COLOR)
end
for stepCount = 1, 15 do
	buffer.writef64(State.InvStepsLUT, stepCount * 8, 1 / stepCount)
end
for slotIdx = 1, TEX_CACHE_SLOTS do
	State.TexCacheOut[slotIdx] = buffer.create(DEFAULT_TEX_SIZE * DEFAULT_TEX_SIZE * 4)
end

-- Tables --
local RenderPipeline = {}

-- ============================================================================
-- 3. ENTIRE SOFTWARE RENDERING PIPELINE IN ONE FUNCTION (`step`)
-- ============================================================================

function RenderPipeline.step(
	Storage: any,
	CameraCFrame: CFrame,
	CameraFOV: number?,
	Width: number?,
	Height: number?,
	EditableImg: EditableImage?,
	TextureBuffers: { [number]: buffer }?,
	TextureSize: number?,
	PlayerPosition: Vector3?
): StepResult
	const F = State.Frame

	-- ========================================================================
	-- PHASE 0: LAZY ONE-TIME BUILD OF ALL 5 UNIT PRIMITIVE MESHES
	-- ========================================================================
	if not State.MeshesReady then
		State.MeshesReady = true
		const Meshes = State.Meshes

		local function buildFace(verts: { vector }, i0: number, i1: number, i2: number, i3: number?, expN: vector?): ShapeFace
			const v0, v1, v2 = verts[i0], verts[i1], verts[i2]
			const cross = vector.cross(v2 - v0, v1 - v0)
			const n = if expN
				then vector.normalize(expN)
				else (if vector.magnitude(cross) > 1e-6 then vector.normalize(cross) else vector.create(0, 1, 0))
			const ax, ay, az = math.abs(n.x), math.abs(n.y), math.abs(n.z)
			local uA, vA = 1, 2
			if ay >= ax and ay >= az then uA, vA = 1, 3 elseif ax >= ay and ax >= az then uA, vA = 3, 2 end
			if vector.dot(cross, n) < 0 then
				if i3 then
					return { V0Off = (i0 - 1) * 12, V1Off = (i3 - 1) * 12, V2Off = (i2 - 1) * 12, V3Off = (i1 - 1) * 12, Normal = n, PointOnFace = v0, UAxisIndex = uA, VAxisIndex = vA }
				end
				return { V0Off = (i0 - 1) * 12, V1Off = (i2 - 1) * 12, V2Off = (i1 - 1) * 12, V3Off = -1, Normal = n, PointOnFace = v0, UAxisIndex = uA, VAxisIndex = vA }
			end
			return { V0Off = (i0 - 1) * 12, V1Off = (i1 - 1) * 12, V2Off = (i2 - 1) * 12, V3Off = if i3 then (i3 - 1) * 12 else -1, Normal = n, PointOnFace = v0, UAxisIndex = uA, VAxisIndex = vA }
		end

		-- 0: Cube
		do
			const v = {
				vector.create(-1, -1, 1), vector.create(1, -1, 1), vector.create(1, 1, 1), vector.create(-1, 1, 1),
				vector.create(-1, -1, -1), vector.create(1, -1, -1), vector.create(1, 1, -1), vector.create(-1, 1, -1),
			}
			Meshes[0] = {
				ShapeId = 0, Name = "Cube", IsAxisAligned = true, VertexCount = 8, LocalVertices = v,
				Faces = {
					buildFace(v, 1, 4, 3, 2, vector.create(0, 0, 1)),
					buildFace(v, 5, 6, 7, 8, vector.create(0, 0, -1)),
					buildFace(v, 1, 2, 6, 5, vector.create(0, -1, 0)),
					buildFace(v, 3, 4, 8, 7, vector.create(0, 1, 0)),
					buildFace(v, 1, 5, 8, 4, vector.create(-1, 0, 0)),
					buildFace(v, 2, 3, 7, 6, vector.create(1, 0, 0)),
				},
			}
		end

		-- 1: Sphere (6 latitude rings x 10 longitude segments)
		do
			const latR, lonS = 6, 10
			const v = { vector.create(0, 1, 0), vector.create(0, -1, 0) } :: { vector }
			const f = {} :: { ShapeFace }
			for ring = 1, latR - 1 do
				const phi = (ring / latR) * math.pi
				const sP, cP = math.sin(phi), math.cos(phi)
				for seg = 0, lonS - 1 do
					const th = (seg / lonS) * (math.pi * 2)
					table.insert(v, vector.create(sP * math.cos(th), cP, sP * math.sin(th)))
				end
			end
			for seg = 0, lonS - 1 do
				const nSeg = (seg + 1) % lonS
				const a, b = 3 + seg, 3 + nSeg
				table.insert(f, buildFace(v, 1, a, b, nil, vector.normalize(v[1] + v[a] + v[b])))
			end
			for ring = 1, latR - 2 do
				const uB = 3 + (ring - 1) * lonS
				const lB = uB + lonS
				for seg = 0, lonS - 1 do
					const nSeg = (seg + 1) % lonS
					const u0, u1, l0, l1 = uB + seg, uB + nSeg, lB + seg, lB + nSeg
					table.insert(f, buildFace(v, l0, u0, u1, l1, vector.normalize(v[u0] + v[u1] + v[l1] + v[l0])))
				end
			end
			const lastB = 3 + (latR - 2) * lonS
			for seg = 0, lonS - 1 do
				const nSeg = (seg + 1) % lonS
				const a, b = lastB + seg, lastB + nSeg
				table.insert(f, buildFace(v, 2, b, a, nil, vector.normalize(v[2] + v[a] + v[b])))
			end
			Meshes[1] = { ShapeId = 1, Name = "Sphere", IsAxisAligned = false, VertexCount = #v, LocalVertices = v, Faces = f }
		end

		-- 2: Cylinder (12 radial segments)
		do
			const segs = 12
			const v = {} :: { vector }
			const f = {} :: { ShapeFace }
			for seg = 0, segs - 1 do
				const th = (seg / segs) * (math.pi * 2)
				table.insert(v, vector.create(math.cos(th), 1, math.sin(th)))
			end
			for seg = 0, segs - 1 do
				const th = (seg / segs) * (math.pi * 2)
				table.insert(v, vector.create(math.cos(th), -1, math.sin(th)))
			end
			for seg = 0, segs - 1 do
				const nSeg = (seg + 1) % segs
				const t0, t1, b0, b1 = 1 + seg, 1 + nSeg, segs + 1 + seg, segs + 1 + nSeg
				table.insert(f, buildFace(v, b0, t0, t1, b1, vector.normalize(vector.create(v[t0].x + v[t1].x, 0, v[t0].z + v[t1].z))))
			end
			for seg = 2, segs - 1 do
				table.insert(f, buildFace(v, 1, seg, seg + 1, nil, vector.create(0, 1, 0)))
				table.insert(f, buildFace(v, segs + 1, segs + seg + 1, segs + seg, nil, vector.create(0, -1, 0)))
			end
			Meshes[2] = { ShapeId = 2, Name = "Cylinder", IsAxisAligned = false, VertexCount = #v, LocalVertices = v, Faces = f }
		end

		-- 3: Triangle / Wedge
		do
			const v = {
				vector.create(-1, -1, 1), vector.create(1, -1, 1), vector.create(1, 1, 1),
				vector.create(-1, 1, 1), vector.create(-1, -1, -1), vector.create(1, -1, -1),
			}
			Meshes[3] = {
				ShapeId = 3, Name = "Triangle", IsAxisAligned = false, VertexCount = 6, LocalVertices = v,
				Faces = {
					buildFace(v, 1, 4, 3, 2, vector.create(0, 0, 1)),
					buildFace(v, 1, 2, 6, 5, vector.create(0, -1, 0)),
					buildFace(v, 5, 6, 3, 4, vector.normalize(vector.create(0, 1, -1))),
					buildFace(v, 1, 5, 4, nil, vector.create(-1, 0, 0)),
					buildFace(v, 2, 3, 6, nil, vector.create(1, 0, 0)),
				},
			}
		end

		-- 4: Double-sided Plane
		do
			const v = { vector.create(-1, 0, 1), vector.create(1, 0, 1), vector.create(1, 0, -1), vector.create(-1, 0, -1) }
			Meshes[4] = {
				ShapeId = 4, Name = "Plane", IsAxisAligned = true, VertexCount = 4, LocalVertices = v,
				Faces = {
					buildFace(v, 2, 1, 4, 3, vector.create(0, 1, 0)),
					buildFace(v, 1, 2, 3, 4, vector.create(0, -1, 0)),
				},
			}
		end
	end

	-- ========================================================================
	-- PHASE 1: FRAMEBUFFER RESIZE, CAMERA BASIS, PROJECTION & FRUSTUM PARAMS
	-- ========================================================================
	const ECSData = Storage.ECSData
	const Positions = Storage.PositionData.GetData() :: buffer
	const Sizes = Storage.SizeData.GetData() :: buffer
	const Directions = Storage.DirectionsData.GetData() :: buffer
	const Visuals = Storage.VisualData.GetData() :: buffer
	const Properties = Storage.PropertiesData.GetData() :: buffer
	const ActiveFlags = ECSData.GetActiveFlags() :: buffer
	const DirtyFlags = ECSData.GetDirtyFlags() :: buffer

	do
		const activeW = math.max(1, math.floor(Width or DEFAULT_WIDTH))
		const activeH = math.max(1, math.floor(Height or DEFAULT_HEIGHT))
		const activeFOV = if CameraFOV and CameraFOV > 0 then CameraFOV else DEFAULT_FOV
		const activeTexSize = math.max(1, math.floor(TextureSize or DEFAULT_TEX_SIZE))
		const rowStride = activeW * 4
		const totalBytes = activeH * rowStride
		const tilesX = math.ceil(activeW / TILE_SIZE)
		const tilesY = math.ceil(activeH / TILE_SIZE)
		const totalTiles = tilesX * tilesY

		if activeW ~= State.Width or activeH ~= State.Height then
			State.Width, State.Height = activeW, activeH
			State.PixelBuffer = buffer.create(totalBytes)
			const stripBytes = math.max(totalBytes, TILE_SIZE * rowStride)
			State.ClearStripTemplate = buffer.create(stripBytes)
			for off = 0, stripBytes - 4, 4 do
				buffer.writeu32(State.ClearStripTemplate, off, PACKED_CLEAR_COLOR)
			end
		end
		if totalTiles > State.TileCap then
			State.TileCap = totalTiles
			State.TileHead = buffer.create(totalTiles * 4)
			State.TileTail = buffer.create(totalTiles * 4)
		end

		const camPosV3 = CameraCFrame.Position
		const camPos = vector.create(camPosV3.X, camPosV3.Y, camPosV3.Z)
		const camRight = vector.create(CameraCFrame.RightVector.X, CameraCFrame.RightVector.Y, CameraCFrame.RightVector.Z)
		const camUp = vector.create(CameraCFrame.UpVector.X, CameraCFrame.UpVector.Y, CameraCFrame.UpVector.Z)
		const camLook = vector.create(CameraCFrame.LookVector.X, CameraCFrame.LookVector.Y, CameraCFrame.LookVector.Z)
		const focal = (activeH * 0.5) / math.tan(math.rad(activeFOV) * 0.5)
		const guardX = (activeW * 0.5 * GUARD_BAND_SCALE) / focal
		const guardY = (activeH * 0.5 * GUARD_BAND_SCALE) / focal
		const cullTanY = CULL_BASE_TAN_Y * (activeFOV / 70)
		const totalBackPad = CULL_BASE_BACK_PAD + (if PlayerPosition then (camPosV3 - PlayerPosition).Magnitude * CULL_PADDING else 0)

		const counts = ECSData.GetCounts()
		const entityCount = math.clamp(counts.EntityECSCount :: number, 0, buffer.len(Positions) // COMPONENT_STRIDE)

		if entityCount > State.BvhCap then
			State.BvhCap = entityCount
			State.BvhNodes = buffer.create(entityCount * 2 * BVH_NODE_STRIDE)
			State.BvhItemBounds = buffer.create(entityCount * BVH_BOUNDS_STRIDE)
			State.BvhItemIndices = buffer.create(entityCount * 4)
			State.BvhDynamicIds = buffer.create(entityCount * 4)
			State.BvhStaticMember = buffer.create(entityCount + 1)
		end
		if entityCount > State.CandCap then
			State.CandCap = entityCount
			State.CandidateIds = buffer.create(entityCount * 4)
			State.VisibleIds = buffer.create(entityCount * 4)
			State.VisibleDepths = buffer.create(entityCount * 4)
			State.SubPositions = buffer.create(entityCount * COMPONENT_STRIDE)
			State.SubSizes = buffer.create(entityCount * COMPONENT_STRIDE)
			State.SubParentIds = buffer.create(entityCount * 4)
			State.MassiveDepths = buffer.create(entityCount * 4)
		end

		F.ActiveW, F.ActiveH, F.ActiveFOV, F.ActiveTexSize = activeW, activeH, activeFOV, activeTexSize
		F.RowStride, F.TotalBytes, F.TilesX, F.TilesY, F.TotalTiles = rowStride, totalBytes, tilesX, tilesY, totalTiles
		F.CamPos, F.CamRight, F.CamUp, F.CamLook = camPos, camRight, camUp, camLook
		F.FocalLength, F.GuardBandX, F.GuardBandY = focal, guardX, guardY
		F.PlaneLeft, F.PlaneRight = vector.create(1, 0, guardX), vector.create(-1, 0, guardX)
		F.PlaneBottom, F.PlaneTop = vector.create(0, 1, guardY), vector.create(0, -1, guardY)
		F.CullTanY, F.CullTanX = cullTanY, cullTanY * (activeW / activeH)
		F.CullOrig = camPos - camLook * totalBackPad
		F.EntityCount, F.ActiveEntityCount = entityCount, counts.ActiveEntityCount :: number
		F.CandidateCount, F.VisibleCount, F.NeedsSort = 0, 0, false
		F.UntexCount, F.TexCount, F.BinCursor = 0, 0, 0
		F.OccHas, F.OccFarZ, F.OccMinX, F.OccMaxX, F.OccMinY, F.OccMaxY = false, 0, 0, 0, 0, 0
	end

	if F.EntityCount > 0 and F.ActiveEntityCount > 0 then
		-- ====================================================================
		-- PHASE 2: VISIBLE-ENTITY RENDER BVH (FRESHNESS, BUILD & 6-PLANE QUERY)
		-- ====================================================================
		do
			const entityCount, activeCount = F.EntityCount, F.ActiveEntityCount
			local needsRebuild = (
				State.BvhStorage ~= Storage
				or entityCount ~= State.BvhLastEntityCount
				or activeCount ~= State.BvhLastActiveCount
			)

			if not needsRebuild then
				const staticMem = State.BvhStaticMember
				const dynIds = State.BvhDynamicIds
				local dynCount = State.BvhDynamicCount
				for entityId = 1, entityCount do
					if buffer.readu8(DirtyFlags, entityId - 1) ~= 0 then
						const kind = buffer.readu8(staticMem, entityId)
						if kind == 1 then
							const pReg = buffer.readu32(Properties, (entityId - 1) * PROPERTIES_STRIDE)
							const canDemote = (not bit32.btest(pReg, FLAG_ANCHORED)) or bit32.btest(pReg, FLAG_HAS_DYNAMIC_ID)
							if canDemote and dynCount < 64 then
								buffer.writeu8(staticMem, entityId, 2)
								buffer.writeu32(dynIds, dynCount * 4, entityId)
								dynCount += 1
							else
								needsRebuild = true
								break
							end
						elseif kind == 0 then
							needsRebuild = true
							break
						end
					end
				end
				State.BvhDynamicCount = dynCount
			end

			if needsRebuild then
				State.BvhStorage = Storage
				State.BvhLastEntityCount = entityCount
				State.BvhLastActiveCount = activeCount
				State.BvhAllocatedBytes = 0
				State.BvhDynamicCount = 0

				const staticData: buffer? = if ECSData.GetStaticData then ECSData.GetStaticData() else nil
				const itemBounds, itemIndices = State.BvhItemBounds, State.BvhItemIndices
				const dynIds, staticMem = State.BvhDynamicIds, State.BvhStaticMember
				local staticCount, dynCount = 0, 0

				for entityId = 1, entityCount do
					if buffer.readu8(ActiveFlags, entityId - 1) == 0 then
						buffer.writeu8(staticMem, entityId, 0)
						continue
					end
					const pReg = buffer.readu32(Properties, (entityId - 1) * PROPERTIES_STRIDE)
					if not bit32.btest(pReg, FLAG_IS_VISIBLE) then
						buffer.writeu8(staticMem, entityId, 0)
						continue
					end
					const isDyn = bit32.btest(pReg, FLAG_HAS_DYNAMIC_ID)
						or (staticData ~= nil and buffer.readu8(staticData, entityId - 1) == 0)
					if isDyn then
						buffer.writeu8(staticMem, entityId, 2)
						buffer.writeu32(dynIds, dynCount * 4, entityId)
						dynCount += 1
						continue
					end

					buffer.writeu8(staticMem, entityId, 1)
					const cOff = (entityId - 1) * COMPONENT_STRIDE
					const dOff = (entityId - 1) * DIRECTION_STRIDE
					const px, py, pz = buffer.readf32(Positions, cOff), buffer.readf32(Positions, cOff + 4), buffer.readf32(Positions, cOff + 8)
					const hx, hy, hz = math.abs(buffer.readf32(Sizes, cOff)) * 0.5, math.abs(buffer.readf32(Sizes, cOff + 4)) * 0.5, math.abs(buffer.readf32(Sizes, cOff + 8)) * 0.5
					local lx, ly, lz = buffer.readf32(Directions, dOff), buffer.readf32(Directions, dOff + 4), buffer.readf32(Directions, dOff + 8)
					local ux, uy, uz = buffer.readf32(Directions, dOff + 12), buffer.readf32(Directions, dOff + 16), buffer.readf32(Directions, dOff + 20)
					local rx, ry, rz = buffer.readf32(Directions, dOff + 24), buffer.readf32(Directions, dOff + 28), buffer.readf32(Directions, dOff + 32)
					if rx * rx + ry * ry + rz * rz < 0.5 then
						lx, ly, lz, ux, uy, uz, rx, ry, rz = 0, 0, -1, 0, 1, 0, 1, 0, 0
					end
					const ex = math.abs(rx) * hx + math.abs(ux) * hy + math.abs(lx) * hz
					const ey = math.abs(ry) * hx + math.abs(uy) * hy + math.abs(ly) * hz
					const ez = math.abs(rz) * hx + math.abs(uz) * hy + math.abs(lz) * hz
					const bOff = (entityId - 1) * BVH_BOUNDS_STRIDE
					buffer.writef32(itemBounds, bOff, px - ex); buffer.writef32(itemBounds, bOff + 4, py - ey); buffer.writef32(itemBounds, bOff + 8, pz - ez)
					buffer.writef32(itemBounds, bOff + 12, px + ex); buffer.writef32(itemBounds, bOff + 16, py + ey); buffer.writef32(itemBounds, bOff + 20, pz + ez)
					buffer.writeu32(itemIndices, staticCount * 4, entityId)
					staticCount += 1
				end
				State.BvhDynamicCount = dynCount

				if staticCount > 0 then
					const nodes, bStack = State.BvhNodes, State.BvhBuildStack
					const maxNodeBytes = State.BvhCap * 2 * BVH_NODE_STRIDE
					local allocBytes = BVH_NODE_STRIDE
					local bTop = 1
					buffer.writeu32(bStack, 0, 0); buffer.writeu32(bStack, 4, 1); buffer.writeu32(bStack, 8, staticCount); buffer.writeu32(bStack, 12, 0)

					while bTop > 0 do
						bTop -= 1
						const fOff = bTop * 16
						const nodeOff = buffer.readu32(bStack, fOff)
						const sIdx = buffer.readu32(bStack, fOff + 4)
						const eIdx = buffer.readu32(bStack, fOff + 8)
						const depth = buffer.readu32(bStack, fOff + 12)

						local mnX, mnY, mnZ = math.huge, math.huge, math.huge
						local mxX, mxY, mxZ = -math.huge, -math.huge, -math.huge
						local cMnX, cMnY, cMnZ = math.huge, math.huge, math.huge
						local cMxX, cMxY, cMxZ = -math.huge, -math.huge, -math.huge
						for i = sIdx, eIdx do
							const eid = buffer.readu32(itemIndices, (i - 1) * 4)
							const bOff = (eid - 1) * BVH_BOUNDS_STRIDE
							const x0, y0, z0 = buffer.readf32(itemBounds, bOff), buffer.readf32(itemBounds, bOff + 4), buffer.readf32(itemBounds, bOff + 8)
							const x1, y1, z1 = buffer.readf32(itemBounds, bOff + 12), buffer.readf32(itemBounds, bOff + 16), buffer.readf32(itemBounds, bOff + 20)
							const cx, cy, cz = (x0 + x1) * 0.5, (y0 + y1) * 0.5, (z0 + z1) * 0.5
							if x0 < mnX then mnX = x0 end; if y0 < mnY then mnY = y0 end; if z0 < mnZ then mnZ = z0 end
							if x1 > mxX then mxX = x1 end; if y1 > mxY then mxY = y1 end; if z1 > mxZ then mxZ = z1 end
							if cx < cMnX then cMnX = cx end; if cy < cMnY then cMnY = cy end; if cz < cMnZ then cMnZ = cz end
							if cx > cMxX then cMxX = cx end; if cy > cMxY then cMxY = cy end; if cz > cMxZ then cMxZ = cz end
						end

						buffer.writef32(nodes, nodeOff, mnX); buffer.writef32(nodes, nodeOff + 4, mnY); buffer.writef32(nodes, nodeOff + 8, mnZ)
						buffer.writef32(nodes, nodeOff + 16, mxX); buffer.writef32(nodes, nodeOff + 20, mxY); buffer.writef32(nodes, nodeOff + 24, mxZ)

						if sIdx >= eIdx or allocBytes + BVH_NODE_STRIDE * 2 > maxNodeBytes or bTop + 2 > BVH_STACK_CAP then
							buffer.writeu32(nodes, nodeOff + 12, buffer.readu32(itemIndices, (sIdx - 1) * 4))
							buffer.writeu32(nodes, nodeOff + 28, 0)
							continue
						end

						local axisOff, split2, maxExt = 0, cMnX + cMxX, cMxX - cMnX
						if (cMxY - cMnY) > maxExt then axisOff, split2, maxExt = 4, cMnY + cMxY, cMxY - cMnY end
						if (cMxZ - cMnZ) > maxExt then axisOff, split2, maxExt = 8, cMnZ + cMxZ, cMxZ - cMnZ end

						local midIdx = (sIdx + eIdx) // 2
						if maxExt > 1e-4 and depth < BVH_SAFE_DEPTH then
							local lI, rI = sIdx, eIdx
							while lI <= rI do
								const lE = buffer.readu32(itemIndices, (lI - 1) * 4)
								const lB = (lE - 1) * BVH_BOUNDS_STRIDE + axisOff
								if buffer.readf32(itemBounds, lB) + buffer.readf32(itemBounds, lB + 12) < split2 then
									lI += 1
								else
									const rE = buffer.readu32(itemIndices, (rI - 1) * 4)
									buffer.writeu32(itemIndices, (lI - 1) * 4, rE)
									buffer.writeu32(itemIndices, (rI - 1) * 4, lE)
									rI -= 1
								end
							end
							if lI > sIdx and lI <= eIdx then midIdx = lI - 1 end
						end

						const leftOff = allocBytes
						const rightOff = allocBytes + BVH_NODE_STRIDE
						allocBytes += BVH_NODE_STRIDE * 2
						buffer.writeu32(nodes, nodeOff + 12, leftOff)
						buffer.writeu32(nodes, nodeOff + 28, rightOff)
						const nextD = depth + 1
						const p1, p2 = bTop * 16, (bTop + 1) * 16
						buffer.writeu32(bStack, p1, rightOff); buffer.writeu32(bStack, p1 + 4, midIdx + 1); buffer.writeu32(bStack, p1 + 8, eIdx); buffer.writeu32(bStack, p1 + 12, nextD)
						buffer.writeu32(bStack, p2, leftOff); buffer.writeu32(bStack, p2 + 4, sIdx); buffer.writeu32(bStack, p2 + 8, midIdx); buffer.writeu32(bStack, p2 + 12, nextD)
						bTop += 2
					end
					State.BvhAllocatedBytes = allocBytes
				end
			end

			-- 6-plane AABB p-vertex frustum traversal
			const outCands = State.CandidateIds
			const maxOut = State.CandCap
			local candCount = 0
			if State.BvhAllocatedBytes > 0 then
				const oX, oY, oZ = F.CullOrig.x, F.CullOrig.y, F.CullOrig.z
				const lX, lY, lZ = F.CamLook.x, F.CamLook.y, F.CamLook.z
				const rX, rY, rZ = F.CamRight.x, F.CamRight.y, F.CamRight.z
				const uX, uY, uZ = F.CamUp.x, F.CamUp.y, F.CamUp.z
				const tanX, tanY = F.CullTanX, F.CullTanY
				const leftNX, leftNY, leftNZ = rX + lX * tanX, rY + lY * tanX, rZ + lZ * tanX
				const rightNX, rightNY, rightNZ = -rX + lX * tanX, -rY + lY * tanX, -rZ + lZ * tanX
				const botNX, botNY, botNZ = uX + lX * tanY, uY + lY * tanY, uZ + lZ * tanY
				const topNX, topNY, topNZ = -uX + lX * tanY, -uY + lY * tanY, -uZ + lZ * tanY

				const nodes, staticMem, qStack = State.BvhNodes, State.BvhStaticMember, State.BvhQueryStack
				local qTop = 1
				buffer.writeu32(qStack, 0, 0)

				while qTop > 0 do
					qTop -= 1
					const nOff = buffer.readu32(qStack, qTop * 4)
					const mnX, mnY, mnZ = buffer.readf32(nodes, nOff) - oX, buffer.readf32(nodes, nOff + 4) - oY, buffer.readf32(nodes, nOff + 8) - oZ
					const mxX, mxY, mxZ = buffer.readf32(nodes, nOff + 16) - oX, buffer.readf32(nodes, nOff + 20) - oY, buffer.readf32(nodes, nOff + 24) - oZ

					if (if lX >= 0 then mxX else mnX) * lX + (if lY >= 0 then mxY else mnY) * lY + (if lZ >= 0 then mxZ else mnZ) * lZ < NEAR_CLIP then continue end
					if (if lX >= 0 then mnX else mxX) * lX + (if lY >= 0 then mnY else mxY) * lY + (if lZ >= 0 then mnZ else mxZ) * lZ > FAR_CLIP then continue end
					if (if leftNX >= 0 then mxX else mnX) * leftNX + (if leftNY >= 0 then mxY else mnY) * leftNY + (if leftNZ >= 0 then mxZ else mnZ) * leftNZ < 0 then continue end
					if (if rightNX >= 0 then mxX else mnX) * rightNX + (if rightNY >= 0 then mxY else mnY) * rightNY + (if rightNZ >= 0 then mxZ else mnZ) * rightNZ < 0 then continue end
					if (if botNX >= 0 then mxX else mnX) * botNX + (if botNY >= 0 then mxY else mnY) * botNY + (if botNZ >= 0 then mxZ else mnZ) * botNZ < 0 then continue end
					if (if topNX >= 0 then mxX else mnX) * topNX + (if topNY >= 0 then mxY else mnY) * topNY + (if topNZ >= 0 then mxZ else mnZ) * topNZ < 0 then continue end

					const rightOff = buffer.readu32(nodes, nOff + 28)
					if rightOff == 0 then
						const leafId = buffer.readu32(nodes, nOff + 12)
						if buffer.readu8(staticMem, leafId) == 1 and candCount < maxOut then
							buffer.writeu32(outCands, candCount * 4, leafId)
							candCount += 1
						end
					elseif qTop + 2 <= BVH_STACK_CAP then
						buffer.writeu32(qStack, qTop * 4, buffer.readu32(nodes, nOff + 12))
						buffer.writeu32(qStack, (qTop + 1) * 4, rightOff)
						qTop += 2
					end
				end
			end

			if State.BvhDynamicCount > 0 then
				const rem = math.min(State.BvhDynamicCount, maxOut - candCount)
				if rem > 0 then
					buffer.copy(outCands, candCount * 4, State.BvhDynamicIds, 0, rem * 4)
					candCount += rem
				end
			end
			F.CandidateCount = candCount
		end

		if F.CandidateCount > 0 then
			-- ================================================================
			-- PHASE 3: DOMINANT FOREGROUND OCCLUDER PREPASS
			-- ================================================================
			do
				const cands = State.CandidateIds
				const oX, oY, oZ = F.CullOrig.x, F.CullOrig.y, F.CullOrig.z
				const lX, lY, lZ = F.CamLook.x, F.CamLook.y, F.CamLook.z
				const rX, rY, rZ = F.CamRight.x, F.CamRight.y, F.CamRight.z
				const uX, uY, uZ = F.CamUp.x, F.CamUp.y, F.CamUp.z
				local bestR = OCCLUDER_MIN_PROJ_RADIUS

				for ci = 0, F.CandidateCount - 1 do
					const eid = buffer.readu32(cands, ci * 4)
					const idx0 = eid - 1
					if buffer.readu8(ActiveFlags, idx0) == 0 then continue end
					if not bit32.btest(buffer.readu32(Properties, idx0 * PROPERTIES_STRIDE), FLAG_IS_VISIBLE) then continue end

					const off = idx0 * COMPONENT_STRIDE
					const relX, relY, relZ = buffer.readf32(Positions, off) - oX, buffer.readf32(Positions, off + 4) - oY, buffer.readf32(Positions, off + 8) - oZ
					const fwdZ = relX * lX + relY * lY + relZ * lZ
					if fwdZ <= NEAR_CLIP or fwdZ > FAR_CLIP then continue end

					const sx, sy, sz = buffer.readf32(Sizes, off), buffer.readf32(Sizes, off + 4), buffer.readf32(Sizes, off + 8)
					const invZ = 1 / fwdZ
					const inscR = math.min(sx, sy, sz) * OCCLUDER_INSCRIBED_FACTOR * invZ
					if inscR > bestR then
						const rad = (sx + sy + sz) * CULL_RADIUS_FACTOR
						const pX = (relX * rX + relY * rY + relZ * rZ) * invZ
						const pY = (relX * uX + relY * uY + relZ * uZ) * invZ
						bestR = inscR
						F.OccHas = true
						F.OccFarZ = fwdZ + rad
						F.OccMinX, F.OccMaxX = pX - inscR, pX + inscR
						F.OccMinY, F.OccMaxY = pY - inscR, pY + inscR
					end
				end
			end

			-- ================================================================
			-- PHASE 4: FRUSTUM & OCCLUDER CANDIDATE FILTERING
			-- ================================================================
			do
				const cands, visIds, visDepths = State.CandidateIds, State.VisibleIds, State.VisibleDepths
				const oX, oY, oZ = F.CullOrig.x, F.CullOrig.y, F.CullOrig.z
				const lX, lY, lZ = F.CamLook.x, F.CamLook.y, F.CamLook.z
				const rX, rY, rZ = F.CamRight.x, F.CamRight.y, F.CamRight.z
				const uX, uY, uZ = F.CamUp.x, F.CamUp.y, F.CamUp.z
				const tanX, tanY = F.CullTanX, F.CullTanY
				const hasOcc, occFarZ = F.OccHas, F.OccFarZ
				const occMinX, occMaxX, occMinY, occMaxY = F.OccMinX, F.OccMaxX, F.OccMinY, F.OccMaxY
				local visCount, prevD, prevId = 0, -math.huge, 0
				local needsSort = false

				for ci = 0, F.CandidateCount - 1 do
					const eid = buffer.readu32(cands, ci * 4)
					const idx0 = eid - 1
					if buffer.readu8(ActiveFlags, idx0) == 0 then continue end
					if not bit32.btest(buffer.readu32(Properties, idx0 * PROPERTIES_STRIDE), FLAG_IS_VISIBLE) then continue end

					const off = idx0 * COMPONENT_STRIDE
					const relX, relY, relZ = buffer.readf32(Positions, off) - oX, buffer.readf32(Positions, off + 4) - oY, buffer.readf32(Positions, off + 8) - oZ
					const sx, sy, sz = buffer.readf32(Sizes, off), buffer.readf32(Sizes, off + 4), buffer.readf32(Sizes, off + 8)
					const rad = (sx + sy + sz) * CULL_RADIUS_FACTOR
					const fwdZ = relX * lX + relY * lY + relZ * lZ
					if fwdZ + rad < NEAR_CLIP or fwdZ - rad > FAR_CLIP then continue end

					const locX = relX * rX + relY * rY + relZ * rZ
					const locY = relX * uX + relY * uY + relZ * uZ
					if math.abs(locX) - rad > fwdZ * tanX or math.abs(locY) - rad > fwdZ * tanY then continue end

					const frontD = fwdZ - rad
					if hasOcc and frontD > occFarZ then
						const invZ = 1 / math.max(NEAR_CLIP, fwdZ)
						const pR = rad * invZ
						const pX, pY = locX * invZ, locY * invZ
						if pX - pR >= occMinX and pX + pR <= occMaxX and pY - pR >= occMinY and pY + pR <= occMaxY then
							continue
						end
					end

					if frontD < prevD or (frontD == prevD and eid < prevId) then needsSort = true end
					prevD, prevId = frontD, eid
					const wOff = visCount * 4
					buffer.writeu32(visIds, wOff, eid)
					buffer.writef32(visDepths, wOff, frontD)
					visCount += 1
				end
				F.VisibleCount, F.NeedsSort = visCount, needsSort
			end

			-- ================================================================
			-- PHASE 5: MASSIVE CUBE/PLANE FRUSTUM SUBDIVISION
			-- ================================================================
			if F.VisibleCount > 0 then
				do
					if F.EntityCount ~= State.SubLastEntityCount or F.ActiveEntityCount ~= State.SubLastActiveCount then
						State.SubLastEntityCount, State.SubLastActiveCount = F.EntityCount, F.ActiveEntityCount
						local sumAxes, visTot = 0, 0
						for eid = 1, F.EntityCount do
							const idx0 = eid - 1
							if buffer.readu8(ActiveFlags, idx0) == 0 then continue end
							if not bit32.btest(buffer.readu32(Properties, idx0 * PROPERTIES_STRIDE), FLAG_IS_VISIBLE) then continue end
							const cOff = idx0 * COMPONENT_STRIDE
							sumAxes += math.abs(buffer.readf32(Sizes, cOff)) + math.abs(buffer.readf32(Sizes, cOff + 4)) + math.abs(buffer.readf32(Sizes, cOff + 8))
							visTot += 1
						end
						State.SubMeanSize = if visTot > 0 then math.max(1, sumAxes / (visTot * 3)) else 8
					end

					const meanSize = State.SubMeanSize
					const planeTrig, cubeTrig = meanSize * PLANE_TRIGGER_MULT, meanSize * CUBE_TRIGGER_MULT
					const axisMin, invMean = meanSize * AXIS_SPLIT_MULT, 1 / meanSize
					const visIds, visDepths = State.VisibleIds, State.VisibleDepths
					const massIds, massDepths = State.CandidateIds, State.MassiveDepths
					local keptCount, massCount = 0, 0

					for idx = 0, F.VisibleCount - 1 do
						const rOff = idx * 4
						const oid = buffer.readu32(visIds, rOff)
						const oDepth = buffer.readf32(visDepths, rOff)
						const sId = bit32.band(bit32.rshift(buffer.readu32(Properties, (oid - 1) * PROPERTIES_STRIDE), 13), 7)
						const trig = if sId == 4 then planeTrig elseif sId == 0 then cubeTrig else math.huge
						const cOff = (oid - 1) * COMPONENT_STRIDE
						const maxAxis = math.max(math.abs(buffer.readf32(Sizes, cOff)), math.abs(buffer.readf32(Sizes, cOff + 4)), math.abs(buffer.readf32(Sizes, cOff + 8)))
						if maxAxis > trig then
							const mOff = massCount * 4
							buffer.writeu32(massIds, mOff, oid)
							buffer.writef32(massDepths, mOff, oDepth)
							massCount += 1
						else
							if keptCount ~= idx then
								const wOff = keptCount * 4
								buffer.writeu32(visIds, wOff, oid)
								buffer.writef32(visDepths, wOff, oDepth)
							end
							keptCount += 1
						end
					end

					if massCount > 0 then
						const subPos, subSiz, subPar = State.SubPositions, State.SubSizes, State.SubParentIds
						const maxCap = State.CandCap
						const oX, oY, oZ = F.CullOrig.x, F.CullOrig.y, F.CullOrig.z
						const clX, clY, clZ = F.CamLook.x, F.CamLook.y, F.CamLook.z
						const crX, crY, crZ = F.CamRight.x, F.CamRight.y, F.CamRight.z
						const cuX, cuY, cuZ = F.CamUp.x, F.CamUp.y, F.CamUp.z
						const tanX, tanY = F.CullTanX, F.CullTanY
						local outCount, subCount = keptCount, 0

						for m = 0, massCount - 1 do
							const mOff = m * 4
							const oid, oDepth = buffer.readu32(massIds, mOff), buffer.readf32(massDepths, mOff)
							const sId = bit32.band(bit32.rshift(buffer.readu32(Properties, (oid - 1) * PROPERTIES_STRIDE), 13), 7)
							const cOff = (oid - 1) * COMPONENT_STRIDE
							const sX, sY, sZ = math.abs(buffer.readf32(Sizes, cOff)), math.abs(buffer.readf32(Sizes, cOff + 4)), math.abs(buffer.readf32(Sizes, cOff + 8))
							const maxSp = if sId == 4 then PLANE_MAX_AXIS_SPLITS else CUBE_MAX_AXIS_SPLITS
							const spX = if sX > axisMin then math.clamp(math.floor(sX * invMean + 0.5), 1, maxSp) else 1
							const spY = if sId ~= 4 and sY > axisMin then math.clamp(math.floor(sY * invMean + 0.5), 1, maxSp) else 1
							const spZ = if sZ > axisMin then math.clamp(math.floor(sZ * invMean + 0.5), 1, maxSp) else 1
							const cells = spX * spY * spZ
							if cells <= 1 or outCount + cells > maxCap or subCount + cells > maxCap then
								if outCount < maxCap then
									buffer.writeu32(visIds, outCount * 4, oid)
									buffer.writef32(visDepths, outCount * 4, oDepth)
									outCount += 1
								end
								continue
							end

							const pX, pY, pZ = buffer.readf32(Positions, cOff), buffer.readf32(Positions, cOff + 4), buffer.readf32(Positions, cOff + 8)
							const dOff = (oid - 1) * DIRECTION_STRIDE
							local lx, ly, lz = buffer.readf32(Directions, dOff), buffer.readf32(Directions, dOff + 4), buffer.readf32(Directions, dOff + 8)
							local ux, uy, uz = buffer.readf32(Directions, dOff + 12), buffer.readf32(Directions, dOff + 16), buffer.readf32(Directions, dOff + 20)
							local rx, ry, rz = buffer.readf32(Directions, dOff + 24), buffer.readf32(Directions, dOff + 28), buffer.readf32(Directions, dOff + 32)
							if rx * rx + ry * ry + rz * rz < 0.5 then
								lx, ly, lz, ux, uy, uz, rx, ry, rz = 0, 0, -1, 0, 1, 0, 1, 0, 0
							end

							const subSX, subSY, subSZ = sX / spX, sY / spY, sZ / spZ
							const subRad = (subSX + subSY + subSZ) * CULL_RADIUS_FACTOR
							const stLX, stLY, stLZ = -0.5 * sX + 0.5 * subSX, -0.5 * sY + 0.5 * subSY, -0.5 * sZ + 0.5 * subSZ
							const hollow = (sId == 0 and spX > 2 and spY > 2 and spZ > 2)

							for ix = 0, spX - 1 do
								const oLX = stLX + ix * subSX
								const bX, bY, bZ = pX + rx * oLX, pY + ry * oLX, pZ + rz * oLX
								const inX = hollow and ix > 0 and ix < spX - 1
								for iy = 0, spY - 1 do
									const oLY = stLY + iy * subSY
									const rX, rY, rZ = bX + ux * oLY, bY + uy * oLY, bZ + uz * oLY
									const inXY = inX and iy > 0 and iy < spY - 1
									for iz = 0, spZ - 1 do
										if inXY and iz > 0 and iz < spZ - 1 then continue end
										const oLZ = stLZ + iz * subSZ
										const spPX, spPY, spPZ = rX + lx * oLZ, rY + ly * oLZ, rZ + lz * oLZ
										const dX, dY, dZ = spPX - oX, spPY - oY, spPZ - oZ
										const fZ = dX * clX + dY * clY + dZ * clZ
										if fZ + subRad < NEAR_CLIP or fZ - subRad > FAR_CLIP then continue end
										const locX = dX * crX + dY * crY + dZ * crZ
										const locY = dX * cuX + dY * cuY + dZ * cuZ
										if math.abs(locX) - subRad > fZ * tanX or math.abs(locY) - subRad > fZ * tanY then continue end

										const scOff = subCount * COMPONENT_STRIDE
										buffer.writef32(subPos, scOff, spPX); buffer.writef32(subPos, scOff + 4, spPY); buffer.writef32(subPos, scOff + 8, spPZ)
										buffer.writef32(subSiz, scOff, subSX); buffer.writef32(subSiz, scOff + 4, subSY); buffer.writef32(subSiz, scOff + 8, subSZ)
										buffer.writeu32(subPar, subCount * 4, oid)
										subCount += 1

										const outOff = outCount * 4
										buffer.writeu32(visIds, outOff, bit32.bor(VIRTUAL_SUB_BIT, subCount))
										buffer.writef32(visDepths, outOff, fZ - subRad)
										outCount += 1
									end
								end
							end
						end
						F.VisibleCount, F.NeedsSort = outCount, true
					end
				end
			end

			-- ================================================================
			-- PHASE 6: FRONT-TO-BACK ASCENDING DEPTH SORT
			-- ================================================================
			if F.NeedsSort and F.VisibleCount > 1 then
				do
					const visDepths, visIds, sStack = State.VisibleDepths, State.VisibleIds, State.SortStack
					const maxPairs = buffer.len(sStack) // 8
					local low, high, sTop = 0, F.VisibleCount - 1, 0

					while true do
						if high - low < INSERTION_SORT_THRESHOLD then
							for i = low + 1, high do
								const kOff = i * 4
								const kD, kId = buffer.readf32(visDepths, kOff), buffer.readu32(visIds, kOff)
								local sc = i - 1
								while sc >= low do
									const sOff = sc * 4
									const sD, sId = buffer.readf32(visDepths, sOff), buffer.readu32(visIds, sOff)
									if sD < kD or (sD == kD and sId <= kId) then break end
									buffer.writef32(visDepths, sOff + 4, sD)
									buffer.writeu32(visIds, sOff + 4, sId)
									sc -= 1
								end
								const iOff = (sc + 1) * 4
								buffer.writef32(visDepths, iOff, kD)
								buffer.writeu32(visIds, iOff, kId)
							end
							if sTop == 0 then break end
							sTop -= 1
							low = buffer.readu32(sStack, sTop * 8)
							high = buffer.readu32(sStack, sTop * 8 + 4)
							continue
						end

						const mid = (low + high) // 2
						const lO, mO, hO = low * 4, mid * 4, high * 4
						local dL, idL = buffer.readf32(visDepths, lO), buffer.readu32(visIds, lO)
						local dM, idM = buffer.readf32(visDepths, mO), buffer.readu32(visIds, mO)
						if dL > dM or (dL == dM and idL > idM) then dL, dM, idL, idM = dM, dL, idM, idL end
						local dH, idH = buffer.readf32(visDepths, hO), buffer.readu32(visIds, hO)
						if dL > dH or (dL == dH and idL > idH) then dL, dH, idL, idH = dH, dL, idH, idL end
						if dM > dH or (dM == dH and idM > idH) then dM, dH, idM, idH = dH, dM, idH, idM end
						buffer.writef32(visDepths, lO, dL); buffer.writeu32(visIds, lO, idL)
						buffer.writef32(visDepths, mO, dM); buffer.writeu32(visIds, mO, idM)
						buffer.writef32(visDepths, hO, dH); buffer.writeu32(visIds, hO, idH)

						const pD, pId = dM, idM
						local l, r = low, high
						while l <= r do
							while l <= high do
								const d, id = buffer.readf32(visDepths, l * 4), buffer.readu32(visIds, l * 4)
								if d > pD or (d == pD and id >= pId) then break end
								l += 1
							end
							while r >= low do
								const d, id = buffer.readf32(visDepths, r * 4), buffer.readu32(visIds, r * 4)
								if d < pD or (d == pD and id <= pId) then break end
								r -= 1
							end
							if l <= r then
								const lo, ro = l * 4, r * 4
								const td, tid = buffer.readf32(visDepths, lo), buffer.readu32(visIds, lo)
								buffer.writef32(visDepths, lo, buffer.readf32(visDepths, ro)); buffer.writeu32(visIds, lo, buffer.readu32(visIds, ro))
								buffer.writef32(visDepths, ro, td); buffer.writeu32(visIds, ro, tid)
								l += 1; r -= 1
							end
						end

						if (r - low) > (high - l) then
							if low < r and sTop < maxPairs then
								buffer.writeu32(sStack, sTop * 8, low); buffer.writeu32(sStack, sTop * 8 + 4, r); sTop += 1
							end
							low = l
						else
							if l < high and sTop < maxPairs then
								buffer.writeu32(sStack, sTop * 8, l); buffer.writeu32(sStack, sTop * 8 + 4, high); sTop += 1
							end
							high = r
						end
					end
				end
			end

			buffer.fill(DirtyFlags, 0, 0, F.EntityCount)

			-- ================================================================
			-- PHASE 7: DUAL-STREAM (32B / 64B) GEOMETRY STAGING & CLIPPING
			-- ================================================================
			if F.VisibleCount > 0 then
				do
					const halfW, halfH = F.ActiveW * 0.5, F.ActiveH * 0.5
					const maxW, maxH = F.ActiveW - 1, F.ActiveH - 1
					const camPos, camRight, camUp, camLook = F.CamPos, F.CamRight, F.CamUp, F.CamLook
					const focal, guardX, guardY = F.FocalLength, F.GuardBandX, F.GuardBandY
					const planeL, planeR, planeB, planeT = F.PlaneLeft, F.PlaneRight, F.PlaneBottom, F.PlaneTop
					const visIds = State.VisibleIds
					const subPos, subSiz, subPar = State.SubPositions, State.SubSizes, State.SubParentIds
					const camVerts, projShape = State.CameraVerts, State.ProjShapeVerts
					const clipA, clipB, projPoly = State.ClipBufA, State.ClipBufB, State.ProjPolyVerts
					const meshes = State.Meshes
					const defaultMesh = meshes[0]
					local untexCount, texCount = 0, 0

					for vi = 0, F.VisibleCount - 1 do
						const rawKey = buffer.readu32(visIds, vi * 4)
						const isVirtual = bit32.btest(rawKey, VIRTUAL_SUB_BIT)
						const subIdx0 = if isVirtual then bit32.band(rawKey, SUB_INDEX_MASK) - 1 else 0
						const entityId = if isVirtual then buffer.readu32(subPar, subIdx0 * 4) else rawKey
						const idx0 = entityId - 1

						const propReg = buffer.readu32(Properties, idx0 * PROPERTIES_STRIDE)
						const shapeId = bit32.band(bit32.rshift(propReg, 13), 7)
						const textureId = bit32.band(bit32.rshift(propReg, 5), 255)
						const visOff = idx0 * VISUAL_STRIDE
						const partR = if textureId == 0 then buffer.readu8(Visuals, visOff) else 255
						const partG = if textureId == 0 then buffer.readu8(Visuals, visOff + 1) else 255
						const partB = if textureId == 0 then buffer.readu8(Visuals, visOff + 2) else 255

						const posSrc = if isVirtual then subPos else Positions
						const sizSrc = if isVirtual then subSiz else Sizes
						const cOff = (if isVirtual then subIdx0 else idx0) * COMPONENT_STRIDE
						const dOff = idx0 * DIRECTION_STRIDE

						const sizeX, sizeY, sizeZ = buffer.readf32(sizSrc, cOff), buffer.readf32(sizSrc, cOff + 4), buffer.readf32(sizSrc, cOff + 8)
						const hX, hY, hZ = sizeX * 0.5, sizeY * 0.5, sizeZ * 0.5
						const rel = vector.create(buffer.readf32(posSrc, cOff), buffer.readf32(posSrc, cOff + 4), buffer.readf32(posSrc, cOff + 8)) - camPos
						const centerZ = vector.dot(rel, camLook)

						local lookA = vector.create(buffer.readf32(Directions, dOff), buffer.readf32(Directions, dOff + 4), buffer.readf32(Directions, dOff + 8))
						local upA = vector.create(buffer.readf32(Directions, dOff + 12), buffer.readf32(Directions, dOff + 16), buffer.readf32(Directions, dOff + 20))
						local rightA = vector.create(buffer.readf32(Directions, dOff + 24), buffer.readf32(Directions, dOff + 28), buffer.readf32(Directions, dOff + 32))
						if vector.dot(rightA, rightA) < 0.5 then
							lookA, upA, rightA = vector.create(0, 0, -1), vector.create(0, 1, 0), vector.create(1, 0, 0)
						end

						const wR, wU, wL = rightA * hX, upA * hY, lookA * hZ
						const rZ, uZ, lZ = vector.dot(wR, camLook), vector.dot(wU, camLook), vector.dot(wL, camLook)
						const extZ = math.abs(rZ) + math.abs(uZ) + math.abs(lZ)
						const maxZ, minZ = centerZ + extZ, centerZ - extZ
						if maxZ < NEAR_CLIP or minZ > FAR_CLIP then continue end

						const centerX, centerY = vector.dot(rel, camRight), vector.dot(rel, camUp)
						const camR = vector.create(vector.dot(wR, camRight), vector.dot(wR, camUp), rZ)
						const camU = vector.create(vector.dot(wU, camRight), vector.dot(wU, camUp), uZ)
						const camL = vector.create(vector.dot(wL, camRight), vector.dot(wL, camUp), lZ)
						const clampedMaxZ = math.max(maxZ, NEAR_CLIP)
						const extX = math.abs(camR.x) + math.abs(camU.x) + math.abs(camL.x)
						if centerX + extX < -clampedMaxZ * guardX or centerX - extX > clampedMaxZ * guardX then continue end
						const extY = math.abs(camR.y) + math.abs(camU.y) + math.abs(camL.y)
						if centerY + extY < -clampedMaxZ * guardY or centerY - extY > clampedMaxZ * guardY then continue end

						const allInside = minZ >= NEAR_CLIP and maxZ <= FAR_CLIP
							and (math.abs(centerX) + extX) <= minZ * guardX
							and (math.abs(centerY) + extY) <= minZ * guardY

						const mesh = meshes[shapeId] or defaultMesh
						do
							const camC = vector.create(centerX, centerY, centerZ)
							if shapeId == 0 then
								const cm, cp = camC - camR, camC + camR
								const cmm, cmp, cpm, cpp = cm - camU, cm + camU, cp - camU, cp + camU
								const v1, v2, v3, v4 = cmm + camL, cpm + camL, cpp + camL, cmp + camL
								const v5, v6, v7, v8 = cmm - camL, cpm - camL, cpp - camL, cmp - camL
								if allInside then
									const iz1 = 1 / v1.z; const s1 = iz1 * focal; buffer.writef32(projShape, 0, math.floor(v1.x * s1 + halfW)); buffer.writef32(projShape, 4, math.floor(-v1.y * s1 + halfH)); buffer.writef32(projShape, 8, iz1)
									const iz2 = 1 / v2.z; const s2 = iz2 * focal; buffer.writef32(projShape, 12, math.floor(v2.x * s2 + halfW)); buffer.writef32(projShape, 16, math.floor(-v2.y * s2 + halfH)); buffer.writef32(projShape, 20, iz2)
									const iz3 = 1 / v3.z; const s3 = iz3 * focal; buffer.writef32(projShape, 24, math.floor(v3.x * s3 + halfW)); buffer.writef32(projShape, 28, math.floor(-v3.y * s3 + halfH)); buffer.writef32(projShape, 32, iz3)
									const iz4 = 1 / v4.z; const s4 = iz4 * focal; buffer.writef32(projShape, 36, math.floor(v4.x * s4 + halfW)); buffer.writef32(projShape, 40, math.floor(-v4.y * s4 + halfH)); buffer.writef32(projShape, 44, iz4)
									const iz5 = 1 / v5.z; const s5 = iz5 * focal; buffer.writef32(projShape, 48, math.floor(v5.x * s5 + halfW)); buffer.writef32(projShape, 52, math.floor(-v5.y * s5 + halfH)); buffer.writef32(projShape, 56, iz5)
									const iz6 = 1 / v6.z; const s6 = iz6 * focal; buffer.writef32(projShape, 60, math.floor(v6.x * s6 + halfW)); buffer.writef32(projShape, 64, math.floor(-v6.y * s6 + halfH)); buffer.writef32(projShape, 68, iz6)
									const iz7 = 1 / v7.z; const s7 = iz7 * focal; buffer.writef32(projShape, 72, math.floor(v7.x * s7 + halfW)); buffer.writef32(projShape, 76, math.floor(-v7.y * s7 + halfH)); buffer.writef32(projShape, 80, iz7)
									const iz8 = 1 / v8.z; const s8 = iz8 * focal; buffer.writef32(projShape, 84, math.floor(v8.x * s8 + halfW)); buffer.writef32(projShape, 88, math.floor(-v8.y * s8 + halfH)); buffer.writef32(projShape, 92, iz8)
								else
									buffer.writef32(camVerts, 0, v1.x); buffer.writef32(camVerts, 4, v1.y); buffer.writef32(camVerts, 8, v1.z)
									buffer.writef32(camVerts, 12, v2.x); buffer.writef32(camVerts, 16, v2.y); buffer.writef32(camVerts, 20, v2.z)
									buffer.writef32(camVerts, 24, v3.x); buffer.writef32(camVerts, 28, v3.y); buffer.writef32(camVerts, 32, v3.z)
									buffer.writef32(camVerts, 36, v4.x); buffer.writef32(camVerts, 40, v4.y); buffer.writef32(camVerts, 44, v4.z)
									buffer.writef32(camVerts, 48, v5.x); buffer.writef32(camVerts, 52, v5.y); buffer.writef32(camVerts, 56, v5.z)
									buffer.writef32(camVerts, 60, v6.x); buffer.writef32(camVerts, 64, v6.y); buffer.writef32(camVerts, 68, v6.z)
									buffer.writef32(camVerts, 72, v7.x); buffer.writef32(camVerts, 76, v7.y); buffer.writef32(camVerts, 80, v7.z)
									buffer.writef32(camVerts, 84, v8.x); buffer.writef32(camVerts, 88, v8.y); buffer.writef32(camVerts, 92, v8.z)
								end
							else
								const lVerts = mesh.LocalVertices
								for k = 1, mesh.VertexCount do
									const lv = lVerts[k]
									const vOff = (k - 1) * 12
									const cv = camC + camR * lv.x + camU * lv.y + camL * lv.z
									if allInside then
										const iz = 1 / cv.z
										const sc = iz * focal
										buffer.writef32(projShape, vOff, math.floor(cv.x * sc + halfW))
										buffer.writef32(projShape, vOff + 4, math.floor(-cv.y * sc + halfH))
										buffer.writef32(projShape, vOff + 8, iz)
									else
										buffer.writef32(camVerts, vOff, cv.x)
										buffer.writef32(camVerts, vOff + 4, cv.y)
										buffer.writef32(camVerts, vOff + 8, cv.z)
									end
								end
							end
						end

						const hasTiling = textureId > 0 and INV_TEXTURE_STUDS_PER_TILE > 0
						const tileX = if hasTiling then math.clamp(math.floor(sizeX * INV_TEXTURE_STUDS_PER_TILE + 0.5), 1, 8) else 1
						const tileY = if hasTiling then math.clamp(math.floor(sizeY * INV_TEXTURE_STUDS_PER_TILE + 0.5), 1, 8) else 1
						const tileZ = if hasTiling then math.clamp(math.floor(sizeZ * INV_TEXTURE_STUDS_PER_TILE + 0.5), 1, 8) else 1
						const localCam = vector.create(-vector.dot(rel, rightA), -vector.dot(rel, upA), -vector.dot(rel, lookA))
						const localSun = vector.create(vector.dot(rightA, SUN_VEC), vector.dot(upA, SUN_VEC), vector.dot(lookA, SUN_VEC))
						const halfSize = vector.create(hX, hY, hZ)
						const isUniform = mesh.IsAxisAligned or (math.abs(hX - hY) < 1e-4 and math.abs(hY - hZ) < 1e-4)
						const invHalf = if not isUniform
							then vector.create(if hX > 1e-4 then 1 / hX else 1, if hY > 1e-4 then 1 / hY else 1, if hZ > 1e-4 then 1 / hZ else 1)
							else vector.zero
						const faces = mesh.Faces

						for fIdx = 1, #faces do
							const face = faces[fIdx]
							const testN = if isUniform then face.Normal else face.Normal * invHalf
							if vector.dot(localCam - face.PointOnFace * halfSize, testN) <= -1e-3 then continue end

							const unitN = if isUniform then face.Normal else vector.normalize(testN)
							const illum = AMBIENT_LIGHT + DIFFUSE_LIGHT * math.max(0, vector.dot(unitN, localSun))
							const packedColor = bit32.bor(math.floor(partR * illum), bit32.lshift(math.floor(partG * illum), 8), bit32.lshift(math.floor(partB * illum), 16), 0xFF000000)
							const scU = if face.UAxisIndex == 1 then tileX elseif face.UAxisIndex == 2 then tileY else tileZ
							const scV = if face.VAxisIndex == 1 then tileX elseif face.VAxisIndex == 2 then tileY else tileZ
							const o0, o1, o2, o3 = face.V0Off, face.V1Off, face.V2Off, face.V3Off
							const isQuad = o3 >= 0

							local polyCount = 0
							if allInside then
								polyCount = if isQuad then 4 else 3
								buffer.writef32(projPoly, 0, buffer.readf32(projShape, o0)); buffer.writef32(projPoly, 4, buffer.readf32(projShape, o0 + 4)); buffer.writef32(projPoly, 8, buffer.readf32(projShape, o0 + 8)); buffer.writef32(projPoly, 12, 0); buffer.writef32(projPoly, 16, scV)
								buffer.writef32(projPoly, 24, buffer.readf32(projShape, o1)); buffer.writef32(projPoly, 28, buffer.readf32(projShape, o1 + 4)); buffer.writef32(projPoly, 32, buffer.readf32(projShape, o1 + 8)); buffer.writef32(projPoly, 36, 0); buffer.writef32(projPoly, 40, 0)
								buffer.writef32(projPoly, 48, buffer.readf32(projShape, o2)); buffer.writef32(projPoly, 52, buffer.readf32(projShape, o2 + 4)); buffer.writef32(projPoly, 56, buffer.readf32(projShape, o2 + 8)); buffer.writef32(projPoly, 60, scU); buffer.writef32(projPoly, 64, if isQuad then 0 else scV)
								if isQuad then
									buffer.writef32(projPoly, 72, buffer.readf32(projShape, o3)); buffer.writef32(projPoly, 76, buffer.readf32(projShape, o3 + 4)); buffer.writef32(projPoly, 80, buffer.readf32(projShape, o3 + 8)); buffer.writef32(projPoly, 84, scU); buffer.writef32(projPoly, 88, scV)
								end
							else
								const x0, y0, z0 = buffer.readf32(camVerts, o0), buffer.readf32(camVerts, o0 + 4), buffer.readf32(camVerts, o0 + 8)
								const x1, y1, z1 = buffer.readf32(camVerts, o1), buffer.readf32(camVerts, o1 + 4), buffer.readf32(camVerts, o1 + 8)
								const x2, y2, z2 = buffer.readf32(camVerts, o2), buffer.readf32(camVerts, o2 + 4), buffer.readf32(camVerts, o2 + 8)
								const c0 = (if z0 < NEAR_CLIP then 1 else 0) + (if z0 > FAR_CLIP then 2 else 0) + (if x0 < -guardX * z0 then 4 else 0) + (if x0 > guardX * z0 then 8 else 0) + (if y0 < -guardY * z0 then 16 else 0) + (if y0 > guardY * z0 then 32 else 0)
								const c1 = (if z1 < NEAR_CLIP then 1 else 0) + (if z1 > FAR_CLIP then 2 else 0) + (if x1 < -guardX * z1 then 4 else 0) + (if x1 > guardX * z1 then 8 else 0) + (if y1 < -guardY * z1 then 16 else 0) + (if y1 > guardY * z1 then 32 else 0)
								const c2 = (if z2 < NEAR_CLIP then 1 else 0) + (if z2 > FAR_CLIP then 2 else 0) + (if x2 < -guardX * z2 then 4 else 0) + (if x2 > guardX * z2 then 8 else 0) + (if y2 < -guardY * z2 then 16 else 0) + (if y2 > guardY * z2 then 32 else 0)
								local andM, orM = bit32.band(c0, c1, c2), bit32.bor(c0, c1, c2)
								local x3, y3, z3 = 0, 0, 0
								if isQuad then
									x3, y3, z3 = buffer.readf32(camVerts, o3), buffer.readf32(camVerts, o3 + 4), buffer.readf32(camVerts, o3 + 8)
									const c3 = (if z3 < NEAR_CLIP then 1 else 0) + (if z3 > FAR_CLIP then 2 else 0) + (if x3 < -guardX * z3 then 4 else 0) + (if x3 > guardX * z3 then 8 else 0) + (if y3 < -guardY * z3 then 16 else 0) + (if y3 > guardY * z3 then 32 else 0)
									andM, orM = bit32.band(andM, c3), bit32.bor(orM, c3)
								end
								if andM ~= 0 then continue end

								buffer.writef32(clipA, 0, x0); buffer.writef32(clipA, 4, y0); buffer.writef32(clipA, 8, z0); buffer.writef32(clipA, 12, 0); buffer.writef32(clipA, 16, scV)
								buffer.writef32(clipA, 24, x1); buffer.writef32(clipA, 28, y1); buffer.writef32(clipA, 32, z1); buffer.writef32(clipA, 36, 0); buffer.writef32(clipA, 40, 0)
								buffer.writef32(clipA, 48, x2); buffer.writef32(clipA, 52, y2); buffer.writef32(clipA, 56, z2); buffer.writef32(clipA, 60, scU); buffer.writef32(clipA, 64, if isQuad then 0 else scV)
								local srcB, dstB, cnt = clipA, clipB, 3
								if isQuad then
									buffer.writef32(clipA, 72, x3); buffer.writef32(clipA, 76, y3); buffer.writef32(clipA, 80, z3); buffer.writef32(clipA, 84, scU); buffer.writef32(clipA, 88, scV)
									cnt = 4
								end

								if orM ~= 0 then
									for pIdx = 0, 5 do
										if not bit32.btest(orM, bit32.lshift(1, pIdx)) then continue end
										local pN, pD = PLANE_NEAR, -NEAR_CLIP
										if pIdx == 1 then pN, pD = PLANE_FAR, FAR_CLIP
										elseif pIdx == 2 then pN, pD = planeL, 0
										elseif pIdx == 3 then pN, pD = planeR, 0
										elseif pIdx == 4 then pN, pD = planeB, 0
										elseif pIdx == 5 then pN, pD = planeT, 0 end

										const nx, ny, nz = pN.x, pN.y, pN.z
										local outCnt = 0
										const lO = (cnt - 1) * 24
										local pX, pY, pZ, pU, pV = buffer.readf32(srcB, lO), buffer.readf32(srcB, lO + 4), buffer.readf32(srcB, lO + 8), buffer.readf32(srcB, lO + 12), buffer.readf32(srcB, lO + 16)
										local prevDist = pX * nx + pY * ny + pZ * nz + pD
										for k = 0, cnt - 1 do
											const rO = k * 24
											const cX, cY, cZ, cU, cV = buffer.readf32(srcB, rO), buffer.readf32(srcB, rO + 4), buffer.readf32(srcB, rO + 8), buffer.readf32(srcB, rO + 12), buffer.readf32(srcB, rO + 16)
											const curDist = cX * nx + cY * ny + cZ * nz + pD
											const pIn, cIn = prevDist >= 0, curDist >= 0
											if pIn ~= cIn then
												const t = prevDist / (prevDist - curDist)
												const wO = outCnt * 24
												buffer.writef32(dstB, wO, pX + (cX - pX) * t); buffer.writef32(dstB, wO + 4, pY + (cY - pY) * t); buffer.writef32(dstB, wO + 8, pZ + (cZ - pZ) * t)
												buffer.writef32(dstB, wO + 12, pU + (cU - pU) * t); buffer.writef32(dstB, wO + 16, pV + (cV - pV) * t)
												outCnt += 1
											end
											if cIn then
												const wO = outCnt * 24
												buffer.writef32(dstB, wO, cX); buffer.writef32(dstB, wO + 4, cY); buffer.writef32(dstB, wO + 8, cZ)
												buffer.writef32(dstB, wO + 12, cU); buffer.writef32(dstB, wO + 16, cV)
												outCnt += 1
											end
											pX, pY, pZ, pU, pV, prevDist = cX, cY, cZ, cU, cV, curDist
										end
										cnt = outCnt
										if cnt < 3 then break end
										srcB, dstB = dstB, srcB
									end
								end

								if cnt < 3 then continue end
								polyCount = cnt
								for k = 0, cnt - 1 do
									const pO = k * 24
									const vx, vy, iz = buffer.readf32(srcB, pO), buffer.readf32(srcB, pO + 4), 1 / buffer.readf32(srcB, pO + 8)
									const sc = iz * focal
									buffer.writef32(projPoly, pO, math.floor(vx * sc + halfW))
									buffer.writef32(projPoly, pO + 4, math.floor(-vy * sc + halfH))
									buffer.writef32(projPoly, pO + 8, iz)
									buffer.writef32(projPoly, pO + 12, buffer.readf32(srcB, pO + 12))
									buffer.writef32(projPoly, pO + 16, buffer.readf32(srcB, pO + 16))
								end
							end

							-- Fan-triangulate into dual 32B untextured / 64B textured streams
							const v0x, v0y, iz0 = buffer.readf32(projPoly, 0), buffer.readf32(projPoly, 4), buffer.readf32(projPoly, 8)
							const u0, v0 = buffer.readf32(projPoly, 12), buffer.readf32(projPoly, 16)
							for triIdx = 2, polyCount - 1 do
								const v1O, v2O = (triIdx - 1) * 24, triIdx * 24
								const v1x, v1y = buffer.readf32(projPoly, v1O), buffer.readf32(projPoly, v1O + 4)
								const v2x, v2y = buffer.readf32(projPoly, v2O), buffer.readf32(projPoly, v2O + 4)
								const area = (v2x - v0x) * (v1y - v0y) - (v2y - v0y) * (v1x - v0x)
								if area <= MIN_TRIANGLE_AREA then continue end
								if math.max(0, math.min(v0x, v1x, v2x)) > math.min(maxW, math.max(v0x, v1x, v2x))
									or math.max(0, math.min(v0y, v1y, v2y)) > math.min(maxH, math.max(v0y, v1y, v2y))
								then
									continue
								end

								const invA = 1 / area
								const sz0 = iz0 * invA
								const sz1 = buffer.readf32(projPoly, v1O + 8) * invA
								const sz2 = buffer.readf32(projPoly, v2O + 8) * invA

								if textureId == 0 then
									if untexCount >= State.UntexCap then
										const nCap = State.UntexCap * 2
										const grown = buffer.create(nCap * UNTEX_STRIDE)
										buffer.copy(grown, 0, State.UntexTris, 0, untexCount * UNTEX_STRIDE)
										State.UntexTris, State.UntexCap = grown, nCap
									end
									const uBuf = State.UntexTris
									const o = untexCount * UNTEX_STRIDE
									buffer.writei16(uBuf, o, v0x); buffer.writei16(uBuf, o + 2, v0y); buffer.writef32(uBuf, o + 4, sz0)
									buffer.writei16(uBuf, o + 8, v1x); buffer.writei16(uBuf, o + 10, v1y); buffer.writef32(uBuf, o + 12, sz1)
									buffer.writei16(uBuf, o + 16, v2x); buffer.writei16(uBuf, o + 18, v2y); buffer.writef32(uBuf, o + 20, sz2)
									buffer.writeu32(uBuf, o + 24, packedColor)
									untexCount += 1
								else
									if texCount >= State.TexCap then
										const nCap = State.TexCap * 2
										const grown = buffer.create(nCap * TEX_STRIDE)
										buffer.copy(grown, 0, State.TexTris, 0, texCount * TEX_STRIDE)
										State.TexTris, State.TexCap = grown, nCap
									end
									const tBuf = State.TexTris
									const o = texCount * TEX_STRIDE
									buffer.writei16(tBuf, o, v0x); buffer.writei16(tBuf, o + 2, v0y); buffer.writef32(tBuf, o + 4, sz0); buffer.writef32(tBuf, o + 8, sz0 * u0); buffer.writef32(tBuf, o + 12, sz0 * v0)
									buffer.writei16(tBuf, o + 16, v1x); buffer.writei16(tBuf, o + 18, v1y); buffer.writef32(tBuf, o + 20, sz1); buffer.writef32(tBuf, o + 24, sz1 * buffer.readf32(projPoly, v1O + 12)); buffer.writef32(tBuf, o + 28, sz1 * buffer.readf32(projPoly, v1O + 16))
									buffer.writei16(tBuf, o + 32, v2x); buffer.writei16(tBuf, o + 34, v2y); buffer.writef32(tBuf, o + 36, sz2); buffer.writef32(tBuf, o + 40, sz2 * buffer.readf32(projPoly, v2O + 12)); buffer.writef32(tBuf, o + 44, sz2 * buffer.readf32(projPoly, v2O + 16))
									buffer.writeu32(tBuf, o + 48, packedColor); buffer.writeu32(tBuf, o + 52, textureId)
									texCount += 1
								end
							end
						end
					end
					F.UntexCount, F.TexCount = untexCount, texCount
				end
			end
		end
	end

	-- ========================================================================
	-- PHASE 8: 2D 32x32 L1 TILE BINNING (FRONT-TO-BACK ORDER PRESERVED)
	-- ========================================================================
	if F.UntexCount == 0 and F.TexCount == 0 then
		buffer.copy(State.PixelBuffer, 0, State.ClearStripTemplate, 0, F.TotalBytes)
	else
		do
			const tileHead, tileTail = State.TileHead, State.TileTail
			const binRef, binNext = State.BinTriRef, State.BinNext
			const tilesX, tilesY = F.TilesX, F.TilesY
			const maxXLim, maxYLim = F.ActiveW - 1, F.ActiveH - 1
			buffer.fill(tileHead, 0, 0xFF, F.TotalTiles * 4)
			buffer.fill(tileTail, 0, 0xFF, F.TotalTiles * 4)

			local binCursor = 0
			for streamKind = 0, 1 do
				const byteCnt = if streamKind == 0 then F.UntexCount * UNTEX_STRIDE else F.TexCount * TEX_STRIDE
				if byteCnt <= 0 then continue end
				const sBuf = if streamKind == 0 then State.UntexTris else State.TexTris
				const stride = if streamKind == 0 then UNTEX_STRIDE else TEX_STRIDE
				const flagBit = if streamKind == 0 then 0 else TEXTURED_FLAG_BIT
				const v1D = if streamKind == 0 then 8 else 16
				const v2D = if streamKind == 0 then 16 else 32
				local rOff = 0

				while rOff < byteCnt do
					const v0x, v0y = buffer.readi16(sBuf, rOff), buffer.readi16(sBuf, rOff + 2)
					const v1x, v1y = buffer.readi16(sBuf, rOff + v1D), buffer.readi16(sBuf, rOff + v1D + 2)
					const v2x, v2y = buffer.readi16(sBuf, rOff + v2D), buffer.readi16(sBuf, rOff + v2D + 2)
					const mnX, mxX = math.max(0, math.min(v0x, v1x, v2x)), math.min(maxXLim, math.max(v0x, v1x, v2x))
					const mnY, mxY = math.max(0, math.min(v0y, v1y, v2y)), math.min(maxYLim, math.max(v0y, v1y, v2y))

					if mnX <= mxX and mnY <= mxY then
						const txMn, txMx = mnX // TILE_SIZE, mxX // TILE_SIZE
						const tyMn, tyMx = mnY // TILE_SIZE, math.min(tilesY - 1, mxY // TILE_SIZE)
						const packedRef = bit32.bor(flagBit, rOff)

						if txMx > txMn and tyMx > tyMn then
							const e0SX, e1SX, e2SX = v2y - v1y, v0y - v2y, v1y - v0y
							const e0SY, e1SY, e2SY = v1x - v2x, v2x - v0x, v0x - v1x
							const stX, stY = txMn * TILE_SIZE, tyMn * TILE_SIZE
							const c0 = (if e0SX > 0 then TILE_MAX_DELTA * e0SX else 0) + (if e0SY > 0 then TILE_MAX_DELTA * e0SY else 0)
							const c1 = (if e1SX > 0 then TILE_MAX_DELTA * e1SX else 0) + (if e1SY > 0 then TILE_MAX_DELTA * e1SY else 0)
							const c2 = (if e2SX > 0 then TILE_MAX_DELTA * e2SX else 0) + (if e2SY > 0 then TILE_MAX_DELTA * e2SY else 0)
							local rowE0 = (stX - v1x) * e0SX + (stY - v1y) * e0SY + c0
							local rowE1 = (stX - v2x) * e1SX + (stY - v2y) * e1SY + c1
							local rowE2 = (stX - v0x) * e2SX + (stY - v0y) * e2SY + c2

							for ty = tyMn, tyMx do
								const rowBase = ty * tilesX
								local curE0, curE1, curE2 = rowE0, rowE1, rowE2
								for tx = txMn, txMx do
									if curE0 >= 0 and curE1 >= 0 and curE2 >= 0 then
										if binCursor >= MAX_BIN_ENTRIES then break end
										const tOff, eOff = (rowBase + tx) * 4, binCursor * 4
										buffer.writeu32(binRef, eOff, packedRef)
										buffer.writei32(binNext, eOff, -1)
										const pTail = buffer.readi32(tileTail, tOff)
										if pTail < 0 then buffer.writei32(tileHead, tOff, binCursor) else buffer.writei32(binNext, pTail * 4, binCursor) end
										buffer.writei32(tileTail, tOff, binCursor)
										binCursor += 1
									end
									curE0 += e0SX * TILE_SIZE; curE1 += e1SX * TILE_SIZE; curE2 += e2SX * TILE_SIZE
								end
								rowE0 += e0SY * TILE_SIZE; rowE1 += e1SY * TILE_SIZE; rowE2 += e2SY * TILE_SIZE
							end
						else
							for ty = tyMn, tyMx do
								const rowBase = ty * tilesX
								for tx = txMn, txMx do
									if binCursor >= MAX_BIN_ENTRIES then break end
									const tOff, eOff = (rowBase + tx) * 4, binCursor * 4
									buffer.writeu32(binRef, eOff, packedRef)
									buffer.writei32(binNext, eOff, -1)
									const pTail = buffer.readi32(tileTail, tOff)
									if pTail < 0 then buffer.writei32(tileHead, tOff, binCursor) else buffer.writei32(binNext, pTail * 4, binCursor) end
									buffer.writei32(tileTail, tOff, binCursor)
									binCursor += 1
								end
							end
						end
					end
					rOff += stride
				end
			end
			F.BinCursor = binCursor
		end

		-- ====================================================================
		-- PHASE 9: CONSERVATIVE HI-Z 32x32 TILE RASTERIZATION & L1 TEX CACHE
		-- ====================================================================
		if F.BinCursor <= 0 then
			buffer.copy(State.PixelBuffer, 0, State.ClearStripTemplate, 0, F.TotalBytes)
		else
			do
				const pixelBuf, clearStrip = State.PixelBuffer, State.ClearStripTemplate
				const tileHead, binRef, binNext = State.TileHead, State.BinTriRef, State.BinNext
				const untexBuf, texBuf = State.UntexTris, State.TexTris
				const tilePxBuf, tileZBuf, tileClear = State.TilePixelBuf, State.TileZBuf, State.TileClearTemplate
				const invStepsLUT = State.InvStepsLUT
				const tilesX, tilesY = F.TilesX, F.TilesY
				const activeW, activeH, rowStride = F.ActiveW, F.ActiveH, F.RowStride
				const texSize = F.ActiveTexSize
				const texMask, texRowBytes = texSize - 1, texSize * 4
				const texTotalBytes, safeMaxUV = texSize * texRowBytes, texSize - 1e-3
				const wrapUVs = INV_TEXTURE_STUDS_PER_TILE > 0

				for ty = 0, tilesY - 1 do
					const tileY0 = ty * TILE_SIZE
					const tileH = math.min(TILE_SIZE, activeH - tileY0)
					const dyMax = tileH - 1
					const rowTileBase = ty * tilesX
					const stripOff = tileY0 * rowStride

					local rowAny = false
					for tx = 0, tilesX - 1 do
						if buffer.readi32(tileHead, (rowTileBase + tx) * 4) >= 0 then rowAny = true; break end
					end
					if not rowAny then
						buffer.copy(pixelBuf, stripOff, clearStrip, 0, tileH * rowStride)
						continue
					end

					for tx = 0, tilesX - 1 do
						const tileX0 = tx * TILE_SIZE
						const tileW = math.min(TILE_SIZE, activeW - tileX0)
						const tileRowBytes = tileW * 4
						const firstEntry = buffer.readi32(tileHead, (rowTileBase + tx) * 4)
						if firstEntry < 0 then
							local dstO = stripOff + tileX0 * 4
							for _ = 0, tileH - 1 do buffer.copy(pixelBuf, dstO, tileClear, 0, tileRowBytes); dstO += rowStride end
							continue
						end

						const dxMax = tileW - 1
						const tileBytes = tileRowBytes * tileH
						local hasDrawn, tileMinZ, tileMaxZ, entryIdx = false, 0, 0, firstEntry

						while entryIdx >= 0 do
							const packedRef = buffer.readu32(binRef, entryIdx * 4)
							const isTex = bit32.btest(packedRef, TEXTURED_FLAG_BIT)
							const triOff = bit32.band(packedRef, OFFSET_VALUE_MASK)
							entryIdx = buffer.readi32(binNext, entryIdx * 4)

							const srcB = if isTex then texBuf else untexBuf
							local e0SX, e1SX, e2SX, e0SY, e1SY, e2SY, e0, e1, e2 = 0, 0, 0, 0, 0, 0, 0, 0, 0
							local invZOrig, invZSX, invZSY, triTileMaxZ, triTileMinZ = 0, 0, 0, 0, 0
							local fullCover, rejected = false, false
							local rStart, rEnd, cMin, cMax = 0, dyMax, 0, dxMax

							do
								const v1O = if isTex then triOff + 16 else triOff + 8
								const v2O = if isTex then triOff + 32 else triOff + 16
								const v0x, v0y, sz0 = buffer.readi16(srcB, triOff), buffer.readi16(srcB, triOff + 2), buffer.readf32(srcB, triOff + 4)
								const v1x, v1y, sz1 = buffer.readi16(srcB, v1O), buffer.readi16(srcB, v1O + 2), buffer.readf32(srcB, v1O + 4)
								const v2x, v2y, sz2 = buffer.readi16(srcB, v2O), buffer.readi16(srcB, v2O + 2), buffer.readf32(srcB, v2O + 4)

								e0SX, e1SX, e2SX = v2y - v1y, v0y - v2y, v1y - v0y
								e0SY, e1SY, e2SY = v1x - v2x, v2x - v0x, v0x - v1x
								e0 = (tileX0 - v1x) * e0SX + (tileY0 - v1y) * e0SY
								e1 = (tileX0 - v2x) * e1SX + (tileY0 - v2y) * e1SY
								e2 = (tileX0 - v0x) * e2SX + (tileY0 - v0y) * e2SY

								if
									(e0 + (if e0SX > 0 then dxMax * e0SX else 0) + (if e0SY > 0 then dyMax * e0SY else 0)) < 0
									or (e1 + (if e1SX > 0 then dxMax * e1SX else 0) + (if e1SY > 0 then dyMax * e1SY else 0)) < 0
									or (e2 + (if e2SX > 0 then dxMax * e2SX else 0) + (if e2SY > 0 then dyMax * e2SY else 0)) < 0
								then
									rejected = true
								else
									invZOrig = e0 * sz0 + e1 * sz1 + e2 * sz2
									invZSX = e0SX * sz0 + e1SX * sz1 + e2SX * sz2
									invZSY = e0SY * sz0 + e1SY * sz1 + e2SY * sz2
									triTileMaxZ = invZOrig + (if invZSX > 0 then dxMax * invZSX else 0) + (if invZSY > 0 then dyMax * invZSY else 0)
									if triTileMaxZ <= tileMinZ then
										rejected = true
									else
										const triMnX, triMxX = math.min(v0x, v1x, v2x), math.max(v0x, v1x, v2x)
										const triMnY, triMxY = math.min(v0y, v1y, v2y), math.max(v0y, v1y, v2y)
										if triMnX <= tileX0 and triMxX >= tileX0 + dxMax and triMnY <= tileY0 and triMxY >= tileY0 + dyMax then
											fullCover = (e0 + (if e0SX < 0 then dxMax * e0SX else 0) + (if e0SY < 0 then dyMax * e0SY else 0)) >= 0
												and (e1 + (if e1SX < 0 then dxMax * e1SX else 0) + (if e1SY < 0 then dyMax * e1SY else 0)) >= 0
												and (e2 + (if e2SX < 0 then dxMax * e2SX else 0) + (if e2SY < 0 then dyMax * e2SY else 0)) >= 0
										end
										if not fullCover then
											rStart, rEnd = math.max(0, triMnY - tileY0), math.min(dyMax, triMxY - tileY0)
											cMin, cMax = math.max(0, triMnX - tileX0), math.min(dxMax, triMxX - tileX0)
										end
										if hasDrawn or fullCover then
											triTileMinZ = invZOrig + (if invZSX < 0 then dxMax * invZSX else 0) + (if invZSY < 0 then dyMax * invZSY else 0)
										end
									end
								end
							end
							if rejected then continue end

							const hasMore = entryIdx >= 0
							const skipZTest = if not hasDrawn then true else (triTileMinZ > tileMaxZ)
							const skipZWrite = not hasMore
							if not hasDrawn then
								if not fullCover then buffer.copy(tilePxBuf, 0, tileClear, 0, tileBytes) end
								if hasMore and not fullCover then buffer.fill(tileZBuf, 0, 0, tileBytes) end
								hasDrawn = true
							end

							const packedCol = buffer.readu32(srcB, if isTex then triOff + 48 else triOff + 24)
							const activeTex: buffer? = if isTex and TextureBuffers then TextureBuffers[buffer.readu32(texBuf, triOff + 52)] else nil

							if not activeTex then
								if fullCover then
									if skipZTest and skipZWrite then
										for o = 0, tileBytes - 4, 4 do buffer.writeu32(tilePxBuf, o, packedCol) end
									else
										local rZ, rOff = invZOrig, 0
										for _ = 0, dyMax do
											local cZ = rZ
											if skipZTest then
												for o = rOff, rOff + dxMax * 4, 4 do buffer.writef32(tileZBuf, o, cZ); buffer.writeu32(tilePxBuf, o, packedCol); cZ += invZSX end
											elseif skipZWrite then
												for o = rOff, rOff + dxMax * 4, 4 do if cZ > buffer.readf32(tileZBuf, o) then buffer.writeu32(tilePxBuf, o, packedCol) end; cZ += invZSX end
											else
												for o = rOff, rOff + dxMax * 4, 4 do if cZ > buffer.readf32(tileZBuf, o) then buffer.writef32(tileZBuf, o, cZ); buffer.writeu32(tilePxBuf, o, packedCol) end; cZ += invZSX end
											end
											rZ += invZSY; rOff += tileRowBytes
										end
									end
								else
									local lx0, lS0, lx1, lS1 = cMin, 0, cMin, 0
									local rx0, rS0, rx1, rS1 = cMax, 0, cMax, 0
									do
										local hasL, hasR = false, false
										if e0SX > 0 then const iv = 1 / e0SX; lx0, lS0, hasL = -(e0 + rStart * e0SY) * iv - 1e-9, -e0SY * iv, true
										elseif e0SX < 0 then const iv = 1 / e0SX; rx0, rS0, hasR = -(e0 + rStart * e0SY) * iv + 1e-9, -e0SY * iv, true end
										if e1SX > 0 then const iv = 1 / e1SX; const xv, xs = -(e1 + rStart * e1SY) * iv - 1e-9, -e1SY * iv; if not hasL then lx0, lS0, hasL = xv, xs, true else lx1, lS1 = xv, xs end
										elseif e1SX < 0 then const iv = 1 / e1SX; const xv, xs = -(e1 + rStart * e1SY) * iv + 1e-9, -e1SY * iv; if not hasR then rx0, rS0, hasR = xv, xs, true else rx1, rS1 = xv, xs end end
										if e2SX > 0 then const iv = 1 / e2SX; const xv, xs = -(e2 + rStart * e2SY) * iv - 1e-9, -e2SY * iv; if not hasL then lx0, lS0 = xv, xs else lx1, lS1 = xv, xs end
										elseif e2SX < 0 then const iv = 1 / e2SX; const xv, xs = -(e2 + rStart * e2SY) * iv + 1e-9, -e2SY * iv; if not hasR then rx0, rS0 = xv, xs else rx1, rS1 = xv, xs end end
									end
									local rOff, rZ = rStart * tileRowBytes, invZOrig + rStart * invZSY
									for _ = rStart, rEnd do
										const sS = math.max(cMin, math.ceil(if lx0 > lx1 then lx0 else lx1))
										const sE = math.min(cMax, math.floor(if rx0 < rx1 then rx0 else rx1))
										if sS <= sE then
											local cZ = rZ + sS * invZSX
											if skipZTest and skipZWrite then
												for o = rOff + sS * 4, rOff + sE * 4, 4 do buffer.writeu32(tilePxBuf, o, packedCol) end
											elseif skipZTest then
												for o = rOff + sS * 4, rOff + sE * 4, 4 do buffer.writef32(tileZBuf, o, cZ); buffer.writeu32(tilePxBuf, o, packedCol); cZ += invZSX end
											elseif skipZWrite then
												for o = rOff + sS * 4, rOff + sE * 4, 4 do if cZ > buffer.readf32(tileZBuf, o) then buffer.writeu32(tilePxBuf, o, packedCol) end; cZ += invZSX end
											else
												for o = rOff + sS * 4, rOff + sE * 4, 4 do if cZ > buffer.readf32(tileZBuf, o) then buffer.writef32(tileZBuf, o, cZ); buffer.writeu32(tilePxBuf, o, packedCol) end; cZ += invZSX end
											end
										end
										lx0 += lS0; lx1 += lS1; rx0 += rS0; rx1 += rS1
										rZ += invZSY; rOff += tileRowBytes
									end
								end
							else
								-- 16-slot L1 pre-shaded texture ring cache lookup/bake
								local bakedTex: buffer = activeTex
								do
									const cacheSrc, cacheKey, cacheLen, cacheOut = State.TexCacheSrc, State.TexCacheKey, State.TexCacheLen, State.TexCacheOut
									const shadeKey = bit32.band(packedCol, 0x00FFFFFF)
									const lastHit = State.TexCacheLastHit
									local found: buffer? = nil
									if cacheSrc[lastHit] == activeTex and cacheKey[lastHit] == shadeKey and cacheLen[lastHit] == texTotalBytes then
										found = cacheOut[lastHit]
									else
										for sl = 1, TEX_CACHE_SLOTS do
											if cacheSrc[sl] == activeTex and cacheKey[sl] == shadeKey and cacheLen[sl] == texTotalBytes then
												State.TexCacheLastHit = sl; found = cacheOut[sl]; break
											end
										end
									end
									if not found then
										const tgt = State.TexCacheNextEvict
										State.TexCacheLastHit = tgt
										State.TexCacheNextEvict = if tgt >= TEX_CACHE_SLOTS then 1 else tgt + 1
										local outB = cacheOut[tgt]
										if buffer.len(outB) < texTotalBytes then outB = buffer.create(texTotalBytes); cacheOut[tgt] = outB end
										cacheSrc[tgt], cacheKey[tgt], cacheLen[tgt] = activeTex, shadeKey, texTotalBytes
										local sR, sG, sB = bit32.band(packedCol, 0xFF), bit32.band(bit32.rshift(packedCol, 8), 0xFF), bit32.band(bit32.rshift(packedCol, 16), 0xFF)
										sR = if sR > 0 then sR + 1 else 0; sG = if sG > 0 then sG + 1 else 0; sB = if sB > 0 then sB + 1 else 0
										for o = 0, texTotalBytes - 4, 4 do
											const tc = buffer.readu32(activeTex, o)
											buffer.writeu32(outB, o, bit32.bor(
												bit32.rshift(bit32.band(tc, 0xFF) * sR, 8),
												bit32.lshift(bit32.rshift(bit32.band(bit32.rshift(tc, 8), 0xFF) * sG, 8), 8),
												bit32.lshift(bit32.rshift(bit32.band(bit32.rshift(tc, 16), 0xFF) * sB, 8), 16),
												0xFF000000
											))
										end
										found = outB
									end
									bakedTex = found :: buffer
								end

								local uSX, vSX, uSY, vSY, rU, rV = 0, 0, 0, 0, 0, 0
								do
									const su0, sv0 = buffer.readf32(texBuf, triOff + 8) * texSize, buffer.readf32(texBuf, triOff + 12) * texSize
									const su1, sv1 = buffer.readf32(texBuf, triOff + 24) * texSize, buffer.readf32(texBuf, triOff + 28) * texSize
									const su2, sv2 = buffer.readf32(texBuf, triOff + 40) * texSize, buffer.readf32(texBuf, triOff + 44) * texSize
									uSX, vSX = e0SX * su0 + e1SX * su1 + e2SX * su2, e0SX * sv0 + e1SX * sv1 + e2SX * sv2
									uSY, vSY = e0SY * su0 + e1SY * su1 + e2SY * su2, e0SY * sv0 + e1SY * sv1 + e2SY * sv2
									rU = (e0 * su0 + e1 * su1 + e2 * su2) + rStart * uSY
									rV = (e0 * sv0 + e1 * sv1 + e2 * sv2) + rStart * vSY
								end

								local lx0, lS0, lx1, lS1 = cMin, 0, cMin, 0
								local rx0, rS0, rx1, rS1 = cMax, 0, cMax, 0
								if not fullCover then
									local hasL, hasR = false, false
									if e0SX > 0 then const iv = 1 / e0SX; lx0, lS0, hasL = -(e0 + rStart * e0SY) * iv - 1e-9, -e0SY * iv, true
									elseif e0SX < 0 then const iv = 1 / e0SX; rx0, rS0, hasR = -(e0 + rStart * e0SY) * iv + 1e-9, -e0SY * iv, true end
									if e1SX > 0 then const iv = 1 / e1SX; const xv, xs = -(e1 + rStart * e1SY) * iv - 1e-9, -e1SY * iv; if not hasL then lx0, lS0, hasL = xv, xs, true else lx1, lS1 = xv, xs end
									elseif e1SX < 0 then const iv = 1 / e1SX; const xv, xs = -(e1 + rStart * e1SY) * iv + 1e-9, -e1SY * iv; if not hasR then rx0, rS0, hasR = xv, xs, true else rx1, rS1 = xv, xs end end
									if e2SX > 0 then const iv = 1 / e2SX; const xv, xs = -(e2 + rStart * e2SY) * iv - 1e-9, -e2SY * iv; if not hasL then lx0, lS0 = xv, xs else lx1, lS1 = xv, xs end
									elseif e2SX < 0 then const iv = 1 / e2SX; const xv, xs = -(e2 + rStart * e2SY) * iv + 1e-9, -e2SY * iv; if not hasR then rx0, rS0 = xv, xs else rx1, rS1 = xv, xs end end
								end

								const absZS16 = math.abs(invZSX * 16)
								local rOff, rZ = rStart * tileRowBytes, invZOrig + rStart * invZSY

								for _ = rStart, rEnd do
									const sS = if fullCover then 0 else math.max(cMin, math.ceil(if lx0 > lx1 then lx0 else lx1))
									const sE = if fullCover then dxMax else math.min(cMax, math.floor(if rx0 < rx1 then rx0 else rx1))
									if sS <= sE then
										local bOff, eOff = rOff + sS * 4, rOff + sE * 4
										local cZ, cUZ, cVZ = rZ + sS * invZSX, rU + sS * uSX, rV + sS * vSX
										local cU, cV = cUZ / cZ, cVZ / cZ

										while bOff <= eOff do
											const rem = ((eOff - bOff) // 4) + 1
											const maxCh = if absZS16 > 0.15 * math.abs(cZ) then 8 else 16
											const isInt = rem > maxCh
											const ch = if isInt then maxCh else rem
											local stU, stV, nZ, nUZ, nVZ, nU, nV, lastU, lastV = 0, 0, cZ, cUZ, cVZ, cU, cV, cU, cV

											if isInt then
												nZ, nUZ, nVZ = cZ + ch * invZSX, cUZ + ch * uSX, cVZ + ch * vSX
												const dE = 1 / nZ
												nU, nV = nUZ * dE, nVZ * dE
												const invCh = if ch == 16 then 0.0625 else 0.125
												stU, stV, lastU, lastV = (nU - cU) * invCh, (nV - cV) * invCh, nU, nV
											elseif ch > 1 then
												const eSt = ch - 1
												const dE = 1 / (cZ + eSt * invZSX)
												lastU, lastV = (cUZ + eSt * uSX) * dE, (cVZ + eSt * vSX) * dE
												const invSt = buffer.readf64(invStepsLUT, eSt * 8)
												stU, stV = (lastU - cU) * invSt, (lastV - cV) * invSt
											end

											const inB = (not wrapUVs)
												and cU >= 1e-3 and lastU >= 1e-3 and cU <= safeMaxUV and lastU <= safeMaxUV
												and cV >= 1e-3 and lastV >= 1e-3 and cV <= safeMaxUV and lastV <= safeMaxUV
											const chEnd = bOff + (ch - 1) * 4

											if skipZTest and skipZWrite and inB then
												for o = bOff, chEnd, 4 do
													buffer.writeu32(tilePxBuf, o, buffer.readu32(bakedTex, math.floor(cV) * texRowBytes + math.floor(cU) * 4))
													cU += stU; cV += stV
												end
											elseif skipZTest and inB then
												for o = bOff, chEnd, 4 do
													buffer.writef32(tileZBuf, o, cZ)
													buffer.writeu32(tilePxBuf, o, buffer.readu32(bakedTex, math.floor(cV) * texRowBytes + math.floor(cU) * 4))
													cZ += invZSX; cU += stU; cV += stV
												end
											elseif inB then
												for o = bOff, chEnd, 4 do
													if cZ > buffer.readf32(tileZBuf, o) then
														if not skipZWrite then buffer.writef32(tileZBuf, o, cZ) end
														buffer.writeu32(tilePxBuf, o, buffer.readu32(bakedTex, math.floor(cV) * texRowBytes + math.floor(cU) * 4))
													end
													cZ += invZSX; cU += stU; cV += stV
												end
											else
												for o = bOff, chEnd, 4 do
													if skipZTest or cZ > buffer.readf32(tileZBuf, o) then
														if not skipZWrite then buffer.writef32(tileZBuf, o, cZ) end
														const tX = if wrapUVs then bit32.band(math.floor(cU), texMask) else math.clamp(math.floor(cU), 0, texMask)
														const tY = if wrapUVs then bit32.band(math.floor(cV), texMask) else math.clamp(math.floor(cV), 0, texMask)
														buffer.writeu32(tilePxBuf, o, buffer.readu32(bakedTex, tY * texRowBytes + tX * 4))
													end
													cZ += invZSX; cU += stU; cV += stV
												end
											end

											bOff = chEnd + 4
											if isInt then cZ, cUZ, cVZ, cU, cV = nZ, nUZ, nVZ, nU, nV end
										end
									end
									if not fullCover then lx0 += lS0; lx1 += lS1; rx0 += rS0; rx1 += rS1 end
									rZ += invZSY; rU += uSY; rV += vSY; rOff += tileRowBytes
								end
							end

							if triTileMaxZ > tileMaxZ then tileMaxZ = triTileMaxZ end
							if fullCover and triTileMinZ > tileMinZ then tileMinZ = triTileMinZ end
						end

						local dstO = stripOff + tileX0 * 4
						if hasDrawn then
							local srcO = 0
							for _ = 0, tileH - 1 do
								buffer.copy(pixelBuf, dstO, tilePxBuf, srcO, tileRowBytes)
								srcO += tileRowBytes; dstO += rowStride
							end
						else
							for _ = 0, tileH - 1 do
								buffer.copy(pixelBuf, dstO, tileClear, 0, tileRowBytes)
								dstO += rowStride
							end
						end
					end
				end
			end
		end
	end

	-- ========================================================================
	-- PHASE 10: OPTIONAL EDITABLEIMAGE UPLOAD & RETURN DIAGNOSTICS
	-- ========================================================================
	if EditableImg then
		EditableImg:WritePixelsBuffer(Vector2.zero, Vector2.new(F.ActiveW, F.ActiveH), State.PixelBuffer)
	end

	return {
		VisibleEntityCount = F.VisibleCount,
		UntexturedTriangleCount = F.UntexCount,
		TexturedTriangleCount = F.TexCount,
		StagedTriangleCount = F.UntexCount + F.TexCount,
		PixelBuffer = State.PixelBuffer,
		Width = F.ActiveW,
		Height = F.ActiveH,
	}
end

return RenderPipeline
