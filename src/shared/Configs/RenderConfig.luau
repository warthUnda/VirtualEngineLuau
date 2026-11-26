--!strict
--!native
--!optimize 2

--[=[
	@class RenderConfig
	Tunable configuration parameters for the software rasterizer, viewport display,
	buffer capacities, parallel worker heuristics, tile/span rasterization, textures,
	procedural shape tessellation, lighting, frustum culling, observer sync, and scene cleaning.
]=]

-- Tables --
local RenderConfig = {}

-- Display & Viewport Settings --

RenderConfig.RenderWidth = 1000 :: number
-- Horizontal pixel ceiling resolution of the renderer's EditableImage and frame buffers.

RenderConfig.RenderHeight = 1000 :: number
-- Vertical pixel ceiling resolution of the renderer's EditableImage and frame buffers.

RenderConfig.RenderTotalPixels = RenderConfig.RenderWidth * RenderConfig.RenderHeight :: number
-- Total pixel count of the renderer canvas ceiling (RenderWidth * RenderHeight).

RenderConfig.RendererScreenGuiName = "RendererScreenGui" :: string
-- Name assigned to the self-created ScreenGui instantiated by Renderer.

RenderConfig.RendererImageLabelName = "ViewportLabel" :: string
-- Name assigned to the full-screen ImageLabel created inside Renderer's ScreenGui.

RenderConfig.UpscaleHysteresisPixels = 8 :: number
-- Minimum horizontal pixel increase required before adaptive viewport scaling upscales below ceiling.

RenderConfig.FrameInFlightTimeout = 0.25 :: number
-- Maximum duration in seconds to wait for an in-flight parallel worker frame before resetting recovery.

-- Worker Pool, Staging & Buffer Capacities --

RenderConfig.ActorCount = 7 :: number
-- Number of parallel worker Actors spawned to stage geometry and rasterize tile bands.

RenderConfig.MaxWorkerSlots = 16 :: number
-- Preallocated worker slot table capacity for stage chunk counts and dual-stream scatter offsets.

RenderConfig.WorkerBufferMultiplier = 4 :: number
-- Per-pixel byte multiplier used to size staged triangle command buffers.

RenderConfig.RenderBufferLayoutSize = 64 :: number
-- Byte stride of a serialized textured triangle (three 16B vertices, 4B RGBA color, 4B TextureId, 8B padding).

RenderConfig.UntexturedBufferLayoutSize = 32 :: number
-- Byte stride of a serialized untextured triangle (three 8B X/Y/InvZ vertices, 4B RGBA color, 4B padding).

RenderConfig.MinRenderStagedCapacity = 64 :: number
-- Minimum triangle capacity floor for controller-side staging buffers.

RenderConfig.MinWorkerStagedTriangles = 1024 :: number
-- Minimum triangle capacity floor for each parallel worker Actor's staging buffers.

RenderConfig.StagedTriangleCapacity = math.max(
	RenderConfig.MinRenderStagedCapacity,
	(RenderConfig.RenderTotalPixels * RenderConfig.WorkerBufferMultiplier) // RenderConfig.RenderBufferLayoutSize
) :: number
-- Derived controller-side triangle capacity per stream (untextured and textured).

RenderConfig.WorkerStagedTriangleCapacity = math.max(
	RenderConfig.MinWorkerStagedTriangles,
	(RenderConfig.RenderTotalPixels * RenderConfig.WorkerBufferMultiplier) // RenderConfig.RenderBufferLayoutSize
) :: number
-- Derived per-worker Actor triangle capacity per stream (untextured and textured).

RenderConfig.MaxClipPolygonVertices = 12 :: number
-- Maximum polygon vertex count buffered during 6-plane Sutherland-Hodgman frustum clipping.

RenderConfig.ClipScratchBufferBytes = RenderConfig.MaxClipPolygonVertices * 24 :: number
-- Byte capacity of each 24-byte-stride polygon clipping scratch buffer (ProjectedVertices, ClipBufferA, ClipBufferB).

RenderConfig.MaxShapeVertices = 64 :: number
-- Minimum vertex scratch capacity for built-in procedural shape meshes in VerticeFile.

-- 2D Tile Rasterizer & Span Perspective Settings --

RenderConfig.RasterTileSize = 36 :: number
-- Square 2D tile dimension in pixels for L1-cache-resident tile binning and conservative Hi-Z rejection.

RenderConfig.MaxTileBinEntries = 262144 :: number
-- Capacity of the per-worker flat tile-bin linked-list buffers (BinTriRef and BinNext).

RenderConfig.SpanFarSubdivisionPixels = 24 :: number
-- Coarse affine sub-span length in pixels for perspective-correct textured scanlines with shallow 1/Z slope.

RenderConfig.SpanNearSubdivisionPixels = 12 :: number
-- Fine affine sub-span length in pixels for perspective-correct textured scanlines with steep 1/Z slope.

RenderConfig.SpanPerspectiveSlopeThreshold = 0.22 :: number
-- Relative 1/Z delta threshold across SpanFarSubdivisionPixels that switches to SpanNearSubdivisionPixels.

-- Worker Band Partitioning & Load-Balancing Heuristics --

RenderConfig.StageWeightedMinEntities = 9 :: number
-- Minimum visible entity count before Pass-1 staging applies front-weighted 3-worker chunk splitting.

RenderConfig.StageFirstWorkerShare = 0.30 :: number
-- Fraction of front-most sorted entities assigned to Worker 1 during 3-worker Pass-1 staging.

RenderConfig.ParallelStageEntityThreshold = 750 :: number
-- Minimum visible entity count before Pass-1 geometry staging fans out across worker Actors (below this, Controller stages in a single pass with zero cross-VM Pass-1 copies).

RenderConfig.UntexturedRowSpanWeight = 1 :: number
-- Multiplier applied to triangle HalfSpan when estimating per-row untextured rasterization cost.

RenderConfig.UntexturedRowBaseCost = 22 :: number
-- Fixed per-row scanline setup cost added when estimating untextured triangle row work.

RenderConfig.TexturedRowSpanWeight = 2.6 :: number
-- Multiplier applied to triangle HalfSpan when estimating per-row textured rasterization cost.

RenderConfig.TexturedRowBaseCost = 28 :: number
-- Fixed per-row scanline setup cost added when estimating textured triangle row work.

RenderConfig.EmptyRowWorkDivisor = 8 :: number
-- Height multiplier (Height * EmptyRowWorkDivisor) dividing TotalTriWork to weight empty/sky rows.

RenderConfig.AdaptiveBandGain = 0.05 :: number
-- Per-frame proportional feedback gain adjusting worker band weights from measured raster CPU times.

RenderConfig.AdaptiveBandErrorClamp = 0.30 :: number
-- Maximum normalized per-frame worker timing error magnitude fed into adaptive band weighting.

RenderConfig.AdaptiveBandMinWeight = 0.05 :: number
-- Minimum normalized scanline work share clamped per parallel worker.

RenderConfig.AdaptiveBandMaxWeight = 0.40 :: number
-- Maximum normalized scanline work share clamped per parallel worker.

-- Texture Cache, Tiling & Registry Settings --

RenderConfig.TextureSize = 64 :: number
-- Power-of-two width and height in texels for cached RGBA texture buffers.

RenderConfig.TextureStudsPerTile = 0 :: number
-- World-space studs covered by one texture repeat on part faces (set <= 0 to stretch 1x1 across each face).

RenderConfig.MaxTextureTileRepeat = 8 :: number
-- Maximum UV tile repeat count clamped per face axis when TextureStudsPerTile > 0.

RenderConfig.MaxTextureRegistryId = 255 :: number
-- Maximum valid numeric TextureId accepted by TextureTable (matches 8-bit ECS TextureId encoding).

RenderConfig.ShadedTextureCacheSlots = 16 :: number
-- Number of slots in each worker's L1 ring cache of pre-lit RGBA texture buffers.

RenderConfig.ShadedTextureSlotBytes = RenderConfig.TextureSize * RenderConfig.TextureSize * 4 :: number
-- Preallocated byte capacity for each slot in the pre-shaded texture ring cache.

RenderConfig.TextureSyncBroadcastFrames = 3 :: number
-- Number of consecutive frames Renderer broadcasts updated texture tables to worker Actors.

-- Procedural Shape Mesh Tessellation --

RenderConfig.SphereLatitudeRings = 6 :: number
-- Latitude ring count used by VerticeFile when building unit Sphere meshes (>= 2).

RenderConfig.SphereLongitudeSegments = 10 :: number
-- Longitude segment count used by VerticeFile when building unit Sphere meshes (>= 3).

RenderConfig.CylinderSegments = 12 :: number
-- Radial segment count used by VerticeFile when building unit Cylinder meshes (>= 3).

-- Lighting, Clear Color & Triangle Area Culling --

RenderConfig.ClearColorR = 15 :: number
-- Red channel (0-255) of the background clear color filled into the pixel buffer each frame.

RenderConfig.ClearColorG = 15 :: number
-- Green channel (0-255) of the background clear color filled into the pixel buffer each frame.

RenderConfig.ClearColorB = 20 :: number
-- Blue channel (0-255) of the background clear color filled into the pixel buffer each frame.

RenderConfig.SunDirection = Vector3.new(-0.4, 0.85, -0.35).Unit :: Vector3
-- Normalized world-space directional light vector used to compute per-face Lambertian illumination.

RenderConfig.AmbientLight = 0.3 :: number
-- Minimum ambient illumination factor (0-1) applied to all rendered part faces.

RenderConfig.MinTriangleArea = 0.5 :: number
-- Minimum screen-space signed double-area (>= 0.5 keeps 1px triangles while culling degenerate slivers).

-- Clipping, Frustum Culling & Observer Sync --

RenderConfig.RenderNearClip = 0.4 :: number
-- Near clipping plane distance in studs for camera-space part rejection and polygon clipping.

RenderConfig.RenderFarClip = 200 :: number
-- Far clipping plane distance in studs for camera-space part rejection and polygon clipping.

RenderConfig.GuardBandScale = 1.25 :: number
-- Screen-space frustum guardband multiplier enabling fast-path projection without edge pop-in.

RenderConfig.CullingReferenceFOV = 70 :: number
-- Reference vertical FOV in degrees corresponding to CullingBaseTanY.

RenderConfig.CullingPaddingAmount = 1.03 :: number
-- Master frustum culling padding multiplier absorbing 1-frame rotation lag.

RenderConfig.CullingBaseTanY = 0.7002 :: number
-- Vertical frustum half-angle tangent at CullingReferenceFOV (tan(35 deg) = 0.7002).

RenderConfig.CullingBaseBackPadding = 3.5 :: number
-- Backward camera-origin shift in studs preventing adjacent geometry pop-in while turning.

RenderConfig.CullingRadiusPaddingFactor = 0.35 :: number
-- Secant-corrected L1 cube circumradius factor preventing rotated corner pop-in at frustum planes.

RenderConfig.CullingNearClip = 0.4 :: number
-- Near clipping plane distance in studs for view frustum culling.

RenderConfig.CullingFarClip = 200 :: number
-- Far clipping plane distance in studs for view frustum culling.

RenderConfig.OccluderInscribedRadiusFactor = 0.32 :: number
-- Conservative scale factor applied to a foreground occluder's smallest axis.

RenderConfig.OccluderMinProjectedRadius = 0.26 :: number
-- Minimum projected screen-space radius required to become the active dominant foreground occluder.

RenderConfig.ObserverHeartbeatInterval = 0.5 :: number
-- Maximum interval in seconds before forcing a client observer state refresh while stationary.

RenderConfig.ObserverMinPositionDeltaSq = 0.0025 :: number
-- Minimum squared camera position change in studs^2 required to transmit an observer update early.

RenderConfig.ObserverMinLookDeltaSq = 1e-5 :: number
-- Minimum squared camera look-vector change required to transmit an observer update early.

RenderConfig.ObserverMinFovDelta = 0.1 :: number
-- Minimum vertical FOV change in degrees required to transmit an observer update early.

-- Scene Cleaner, Depth Sort, Subdivision & Render BVH --

RenderConfig.CleanerTickInterval = 0 :: number
-- Yield duration in seconds between client RendererCleaner culling passes (0 = RenderStepped).

RenderConfig.CleanerPlayerMoveThreshold = 1e-3 :: number
-- Minimum player position delta in studs triggering a RendererCleaner visibility sync.

RenderConfig.CleanerDefaultMeanPartSize = 8 :: number
-- Fallback mean visible part size in studs used when computing massive-part subdivision thresholds.

RenderConfig.CleanerSortStackDepth = 64 :: number
-- Explicit iterative quicksort range stack depth (8 bytes per range pair) in CleanerHelper.

RenderConfig.CleanerInsertionSortThreshold = 14 :: number
-- Partition span size below which front-to-back quicksort switches to insertion sort.

RenderConfig.SubdividePlaneTriggerMultiplier = 3.0 :: number
-- Multiple of mean part size above which Plane entities subdivide into frustum-culled virtual cells.

RenderConfig.SubdividePlaneMaxAxisSplits = 6 :: number
-- Maximum virtual subdivisions per axis for oversized Plane entities.

RenderConfig.SubdivideCubeTriggerMultiplier = 12.0 :: number
-- Multiple of mean part size above which Cube entities subdivide into frustum-culled virtual cells.

RenderConfig.SubdivideCubeMaxAxisSplits = 2 :: number
-- Maximum virtual subdivisions per axis for oversized Cube entities.

RenderConfig.SubdivideAxisMinMultiplier = 1.5 :: number
-- Minimum axis size multiple of mean part size required before splitting that axis.

RenderConfig.RenderBVHNodeMultiplier = 2 :: number
-- Binary tree node capacity multiplier per entity slot in RenderBVHHelper (MaxEntities * Multiplier * 32B).

RenderConfig.RenderBVHDynamicDemoteBudget = 256 :: number
-- Maximum dirty static entities lazily demoted to dynamic candidates before rebuilding the Render BVH.

return RenderConfig
