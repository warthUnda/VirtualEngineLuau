--!strict
--!optimize 2

--[=[
	@class RenderConfig
	Centralized configuration constants for the software tile rasterizer,
	parallel Actor partitioning, frustum culling, virtual subdivision, and
	parallel billboard sprite rendering.
]=]

-- Tables --
local RenderConfig = {}

--[=[ Base internal render target width ceiling in pixels. ]=]
RenderConfig.RenderWidth = 320 :: number
--[=[ Base internal render target height ceiling in pixels. ]=]
RenderConfig.RenderHeight = 240 :: number
--[=[ Fixed vertical scanline overlay band count (independent of dynamic resolution downscaling). ]=]
RenderConfig.ScanlineBandCount = 120 :: number

--[=[ Name of the PlayerGui ScreenGui hosting the viewport. ]=]
RenderConfig.RendererScreenGuiName = "RendererScreenGui" :: string
--[=[ Name of the ImageLabel displaying the EditableImage. ]=]
RenderConfig.RendererImageLabelName = "ViewportLabel" :: string

--[=[ Minimum pixel delta required before upscaling internal resolution. ]=]
RenderConfig.UpscaleHysteresisPixels = 4 :: number
--[=[ Watchdog timeout (seconds) before resetting an in-flight worker frame. ]=]
RenderConfig.FrameInFlightTimeout = 0.25 :: number
--[=[ Target maximum render cadence in frames per second (`0` disables rate limiting so every frame renders). ]=]
RenderConfig.RenderTargetFPS = 0 :: number

--[=[ Number of parallel Actor workers spawned on the client. ]=]
RenderConfig.ActorCount = 6 :: number
--[=[ Maximum supported worker slot count for static array pools. ]=]
RenderConfig.MaxWorkerSlots = 16 :: number
--[=[ Multiplier sizing staged triangle buffers relative to total pixels. ]=]
RenderConfig.WorkerBufferMultiplier = 2 :: number

--[=[ Byte stride of a staged textured triangle record. ]=]
RenderConfig.RenderBufferLayoutSize = 64 :: number
--[=[ Byte stride of a staged untextured triangle record. ]=]
RenderConfig.UntexturedBufferLayoutSize = 32 :: number
--[=[ Minimum staged triangle capacity on the main controller. ]=]
RenderConfig.MinRenderStagedCapacity = 64 :: number
--[=[ Minimum staged triangle capacity per parallel worker Actor. ]=]
RenderConfig.MinWorkerStagedTriangles = 1024 :: number
--[=[ Initial demand-grown untextured triangle capacity per worker band. ]=]
RenderConfig.InitialWorkerUntexCapacity = 1536 :: number
--[=[ Initial demand-grown textured triangle capacity per worker band. ]=]
RenderConfig.InitialWorkerTexCapacity = 384 :: number
--[=[ Initial 64B cache-line tile-bin chunk capacity per worker band. ]=]
RenderConfig.InitialTileBinChunks = 1536 :: number
--[=[ Initial pre-computed untextured triangle setup slots per worker band. ]=]
RenderConfig.InitialTileSetupUntex = 768 :: number
--[=[ Initial pre-computed textured triangle setup slots per worker band. ]=]
RenderConfig.InitialTileSetupTex = 256 :: number

--[=[ Maximum vertices produced by Sutherland-Hodgman 6-plane guard-band clipping. ]=]
RenderConfig.MaxClipPolygonVertices = 12 :: number
--[=[ Minimum vertex scratch capacity across procedural shape meshes. ]=]
RenderConfig.MaxShapeVertices = 128 :: number

--[=[ Tile edge dimension in pixels for L1-resident tile rasterization. ]=]
RenderConfig.RasterTileSize = 32 :: number
--[=[ Maximum linked-list bin entries per worker band pass. ]=]
RenderConfig.MaxTileBinEntries = 524288 :: number
--[=[ Perspective-correct UV subdivision span length (pixels) on gentle slopes. ]=]
RenderConfig.SpanFarSubdivisionPixels = 32 :: number
--[=[ Perspective-correct UV subdivision span length (pixels) on steep slopes. ]=]
RenderConfig.SpanNearSubdivisionPixels = 16 :: number
--[=[ Relative InvZ slope threshold switching between far and near span chunks. ]=]
RenderConfig.SpanPerspectiveSlopeThreshold = 0.22 :: number

--[=[ Minimum entity count before weighted 3-worker stage split activates. ]=]
RenderConfig.StageWeightedMinEntities = 9 :: number
--[=[ Share assigned to worker 1 in 3-worker stage partitioning. ]=]
RenderConfig.StageFirstWorkerShare = 0.30 :: number
--[=[ Visible entity threshold above which geometry staging fans out across Actors. ]=]
RenderConfig.ParallelStageEntityThreshold = 96 :: number

RenderConfig.UntexturedRowSpanWeight = 1 :: number
RenderConfig.UntexturedRowBaseCost = 22 :: number
RenderConfig.TexturedRowSpanWeight = 2.6 :: number
RenderConfig.TexturedRowBaseCost = 28 :: number
RenderConfig.EmptyRowWorkDivisor = 8 :: number

RenderConfig.AdaptiveBandGain = 0.05 :: number
RenderConfig.AdaptiveBandErrorClamp = 0.30 :: number
RenderConfig.AdaptiveBandMinWeight = 0.05 :: number
RenderConfig.AdaptiveBandMaxWeight = 0.40 :: number

--[=[ Resampled square texture dimension in texels. ]=]
RenderConfig.TextureSize = 64 :: number
--[=[ World studs per texture tile repeat (0 disables world-space tiling). ]=]
RenderConfig.TextureStudsPerTile = 0 :: number
--[=[ Maximum texture repeats along any single part axis. ]=]
RenderConfig.MaxTextureTileRepeat = 8 :: number
--[=[ Maximum 8-bit texture registry identifier (1..255). ]=]
RenderConfig.MaxTextureRegistryId = 255 :: number
--[=[ Number of Clock-LRU pre-shaded texture slots per VM. ]=]
RenderConfig.ShadedTextureCacheSlots = 4 :: number
--[=[ Redundant Actor broadcast frames when EditableImage or textures change. ]=]
RenderConfig.TextureSyncBroadcastFrames = 3 :: number

--[=[ Byte stride of a staged billboard sprite quad record. ]=]
RenderConfig.SpriteQuadStride = 48 :: number
--[=[ Initial capacity for staged billboard sprites per frame. ]=]
RenderConfig.MaxVisibleSprites = 256 :: number

RenderConfig.SphereLatitudeRings = 8 :: number
RenderConfig.SphereLongitudeSegments = 14 :: number
RenderConfig.CylinderSegments = 16 :: number

RenderConfig.SunDirection = Vector3.new(-0.4, 0.85, -0.35).Unit :: Vector3
RenderConfig.AmbientLight = 0.3 :: number
RenderConfig.MinTriangleArea = 0.5 :: number

RenderConfig.RenderNearClip = 0.4 :: number
RenderConfig.RenderFarClip = 320 :: number
RenderConfig.GuardBandScale = 1.25 :: number

--[=[ Planar shadow distance, caster, receiver, and cast-length ceilings. ]=]
RenderConfig.ShadowDistance = 180 :: number
RenderConfig.ShadowMaxCasters = 64 :: number
RenderConfig.ShadowMaxReceivers = 8 :: number
RenderConfig.ShadowMaxCastDistance = 64 :: number

--[=[ ViewCulling, dominant occluder, observer sync, and virtual subdivision tunables. ]=]
RenderConfig.UseBvhCulling = true :: boolean
RenderConfig.CullingReferenceFOV = 70 :: number
RenderConfig.CullingPaddingAmount = 1.03 :: number
RenderConfig.CullingBaseBackPadding = 3.5 :: number
RenderConfig.CullingRadiusPaddingFactor = 0.35 :: number
RenderConfig.CullingNearClip = 0.4 :: number
RenderConfig.CullingFarClip = 320 :: number
RenderConfig.OccluderInscribedRadiusFactor = 0.32 :: number
RenderConfig.OccluderMinProjectedRadius = 0.26 :: number

RenderConfig.ObserverHeartbeatInterval = 0.5 :: number
RenderConfig.ObserverMinPositionDeltaSq = 0.0025 :: number
RenderConfig.ObserverMinLookDeltaSq = 1e-5 :: number
RenderConfig.ObserverMinFovDelta = 0.1 :: number

RenderConfig.CleanerDefaultMeanPartSize = 8 :: number
RenderConfig.CleanerSortStackDepth = 64 :: number
RenderConfig.CleanerInsertionSortThreshold = 14 :: number
RenderConfig.SubdividePlaneTriggerMultiplier = 3.0 :: number
RenderConfig.SubdividePlaneMaxAxisSplits = 6 :: number
RenderConfig.SubdivideCubeTriggerMultiplier = 12.0 :: number
RenderConfig.SubdivideCubeMaxAxisSplits = 2 :: number
RenderConfig.SubdivideAxisMinMultiplier = 1.5 :: number

return RenderConfig
