# Software Rasterization & Parallel Rendering Pipeline

## Classification & Domain Terminology
- **Domain:** Real-Time Software 3D Rasterizer & Graphics Engine (Client-Sided)
- **Subsystem:** Branchless BVH Frustum Culler, 2-Pass Parallel Actor Geometry & 2D Tile-Based Rasterizer (`RasterTileSize`, `36×36` default)
- **Raster Architecture:** Dual-Stream (`32B` untextured / `64B` textured, aligned) 2D `RasterTileSize` (`36×36` default) L1-Tile Rasterizer with Reverse Head-Prepend Binning, Multi-Tile Gradient Setup Cache, Conservative + Lazy Diagonal Tile Hi-Z (`TileMinZ`/`TileMaxZ`), Dirty-Y Sky-Skip Partitioning, and Direct Per-Band `EditableImage:WritePixelsBuffer` Upload
- **Clipping Model:** 6-Bit Outcode Masked 3D Camera-Space Sutherland-Hodgman Polygon Clipping

---

## Consolidated Module Layout (`src/shared/Utilities/Render/`)

- **Camera (`Camera/`):**
  - `CameraService.luau` — Single-player OOP camera singleton, frame stepping (`StepFrame`), FOV/sensitivity controls, and player sync hooks.
  - `CameraStore.luau`, `CameraHelper.luau`, `CameraLibrary/` — Camera instance storage, helper getters/setters, and public initialization wrapper.
- **Root (`init.luau`):**
  - `init.luau` (`Renderer`) — Renderer lifecycle (`Renderer.New`), adaptive resolution syncing, camera/guardband plane caching, and 2-pass frame dispatch (`DrawFrame`).
- **Core (`Core/`):**
  - `VerticeFile.luau` — Built-in shape meshes (`0=Cube`, `1=Sphere`, `2=Cylinder`, `3=Triangle`, `4=Plane`), prebuilt `ShapeData`, `MaxShapeVertices`, and ID/name translators (`GetShapeName`, `GetShapeId`, `GetShapeData`).
  - `ViewCulling.luau` — Frustum plane extraction, dominant-occluder prepass (`PrepassDominantOccluderCandidates`, `FilterCandidatesFrontToBack`), single-entity culling (`IsEntityCulled`), and observer codec re-exports from `ViewObserverCodec`.
  - `RenderMath.luau` — Camera-space OBB/vertex projection (`TransformShapeCameraVertices`), outcode-masked 3D polygon clipper (`ClipAndProjectFace` with `CameraFrame`/`ClipScratch` structs), and triangle batch submission.
  - `MathModule.luau` — Homogeneous raster math helpers, scanline triangle rasterizer, and 4x4 matrix/CFrame utilities.
  - `TileRasterizerMath.luau` — Unified 2D `RasterTileSize` (`36×36` default) tile binner, 16-slot L1 pre-shaded texture ring cache (`GetShadedTexture`), hoisted untextured/textured rasterizers (`RasterizeUntexturedTile`, `RasterizeTexturedTile`, `DrawPreShadedSpan`), and conservative Tile Hi-Z (`RasterizeBandDual` via `BandRenderInput`, `SpanDrawInput`, `TileTriInput` structs).
  - `BufferHelper.luau`, `ViewObserverCodec.luau` — Preallocated clear templates, dirty-row helpers, and compact observer codec.
- **Controller & Workers (`Controller/`, `Worker/`):**
  - `RenderWorkerGateway.luau` — Actor pool coordinator, display GUI/`EditableImage` creation, pass synchronization, and direct per-band `EditableImage:WritePixelsBuffer` upload (`DispatchStageChunks`, `DispatchTileBands`).
  - `RenderEntityStageHelper.luau` — Geometry staging (8-corner cube fast path, OBB all-inside path, and general shape clipping) parameterized via `CameraFrame`, `EntitySlice`, `StageScratch`, and `StageOutput` structs.
  - `WorkerPartitionHelper.luau` — Scanline work recording, adaptive row-band partitioning (`PartitionWorkerBands`, `UpdateAdaptiveBandWeights`), and front-to-back dual-stream chunk scattering (`ScatterDualChunksToWorkers` via `ScatterRequest`).
  - `ParallelWorker.client.luau` — Parallel `Actor` worker script executing `"Stage Entities"` and `"Execute Rendering"` with reused per-worker struct contexts and zero per-frame band/chunk heap allocations.
- **Scene, Texture & Storage (`Scene/`, `Texture/`, `ECSStorage/`):**
  - `RendererCleaner.client.luau`, `RenderBVHHelper.luau`, `CleanerHelper.luau` — Visible-entity 32-byte flat BVH traversal, oversized AABB frustum-culled subdivision, and front-to-back depth sorting (`SortAscendingByDepth`).
  - `TextureTable.luau` — Thread-safe texture registry (`RegisterUrl`, `RegisterEntryWithId`) and nearest-neighbor RGBA resampler (`ResampleTextureBuffer`) decoding assets into `64×64` buffers.
  - `ECSStorage/` — Flat Structure-of-Arrays render entity storage.

---

## End-to-End Frame Lifecycle (How to Read the Pipeline)

```
ObjectStorage (all world entities)
   │
   ▼  [Scene] RendererCleaner + RenderBVHHelper + CleanerHelper
RenderECSStorage (visible, frustum-culled, front-to-back sorted entities)
   │
   ▼  [Staging] Renderer:DrawFrame()
   ├─ EntityCount <= ParallelStageEntityThreshold (default 2000): Single-pass Controller StageEntitiesDual()
   └─ EntityCount >  ParallelStageEntityThreshold: Parallel Pass-1 "Stage Entities" → "Return Staged Geometry"
   │
   ▼  WorkerPartitionHelper.PartitionWorkerBands() + ScatterDualChunksToWorkers()
   │
   ▼  [Raster Dispatch] RenderWorkerGateway.DispatchTileBands()
ParallelWorker ("Execute Rendering") → TileRasterizerMath.RasterizeBandDual()
   │  Bins triangles into `RasterTileSize` tiles → Hi-Z test → Untex/Tex tile raster → BandPixelBuf
   │  task.synchronize() → TargetEditableImage:WritePixelsBuffer(...) directly in worker (0 pixel cross-VM copy)
   ▼  "Return Render Calculations" (scalar timings only) → Renderer (handleBandReturned)
```

### Pass 1 — Geometry Staging (Single-Pass Default / Parallel Fallback)
1. When `EntityCount <= ParallelStageEntityThreshold` (default `2000`), `Renderer:DrawFrame()` stages directly in the Controller VM via `RenderEntityStageHelper.StageEntitiesDual`, avoiding cross-VM Pass-1 buffer copies and the Pass-1 Actor barrier. Above the threshold, `RenderWorkerGateway.DispatchStageChunks` fans out across `ActorCount` workers (`ComputeStageChunkCounts`).
2. `StageEntitySlice` extracts `FLAG_IS_VISIBLE` (bit 2), `TextureId` (bits 5–12), and `ShapeId` (bits 13–15) from `PropReg`, projects via the 8-corner Cube fast path or `TransformShapeCameraVertices` + `ClipAndProjectFace`, emits `32B` untextured / `64B` textured triangles (`SZ = InvZ / Area`), and records per-row scanline cost deltas into `RowWorkDiff`.

### Pass 2 — Band Partitioning, Tile Rasterization & Direct Worker Upload (`"Execute Rendering"`)
1. `WorkerPartitionHelper.PartitionWorkerBands` assigns contiguous scanline bands `[BandStartY .. BandEndY]` across `ActorCount` workers, and `ScatterDualChunksToWorkers` scatters front-to-back dual-stream slices into per-worker buffers.
2. Each worker runs `TileRasterizerMath.RasterizeBandDual` in parallel (`RasterTileSize` tile linked lists, conservative Tile Hi-Z, hoisted pre-shaded spans).
3. After rasterizing its disjoint band into `CachedBandSlice`, each worker synchronizes briefly (`task.synchronize()`), calls `TargetEditableImage:WritePixelsBuffer` directly from its own buffer (eliminating the `~4 MB/frame` cross-VM pixel `SendMessage` copy), desynchronizes, and sends only compact scalar completion timings back to `Renderer`.

---

## Binary Buffer Layouts

### Untextured Triangle Stream (`32` bytes / triangle, `UntexturedBufferLayoutSize`)
| Offset | Size | Type | Field |
| :--- | :--- | :--- | :--- |
| `0..3` | 4B | `i16, i16` | `V0X, V0Y` |
| `4..7` | 4B | `f32` | `SZ0` (`InvZ0 / Area`) |
| `8..11` | 4B | `i16, i16` | `V1X, V1Y` |
| `12..15` | 4B | `f32` | `SZ1` (`InvZ1 / Area`) |
| `16..19` | 4B | `i16, i16` | `V2X, V2Y` |
| `20..23` | 4B | `f32` | `SZ2` (`InvZ2 / Area`) |
| `24..27` | 4B | `u32` | `PackedColor` (`0xAABBGGRR`) |
| `28..31` | 4B | — | Alignment padding |

### Textured Triangle Stream (`64` bytes / triangle, `RenderBufferLayoutSize`)
| Offset | Size | Type | Field |
| :--- | :--- | :--- | :--- |
| `0..15` | 16B | `i16, i16, f32, f32, f32` | `V0X, V0Y, SZ0, SZ0*U0, SZ0*V0` |
| `16..31` | 16B | `i16, i16, f32, f32, f32` | `V1X, V1Y, SZ1, SZ1*U1, SZ1*V1` |
| `32..47` | 16B | `i16, i16, f32, f32, f32` | `V2X, V2Y, SZ2, SZ2*U2, SZ2*V2` |
| `48..51` | 4B | `u32` | `PackedColor` (`0xAABBGGRR`) |
| `52..55` | 4B | `u32` | `TextureId` (`1..255`) |
| `56..63` | 8B | — | Alignment padding |

- **Triangle Bounds (`4B` / triangle):** `u16 MinY`, `u16 MaxY` (used by `ScatterDualChunksToWorkers`).
- **ECS Properties Register (`4B` / entity):** bit `2` = `FLAG_IS_VISIBLE`, bits `5..12` = `TextureId`, bits `13..15` = `ShapeId`.

---

## Key Architectural Mechanisms & Tradeoffs

### 1. Zero-Parameter-Bloat Struct Contexts
Hot-path pipelines pass pre-allocated, reusable typed contexts (`CameraFrame`, `EntitySlice`, `StageScratch`, `StageOutput`, `ClipScratch`, `BandRenderInput`, `SpanDrawInput`, `TileTriInput`, `ScatterRequest`) instead of 15–42 loose scalar arguments, preserving zero per-frame table allocations inside `ParallelWorker`.

### 2. BVH Frustum Culling & Front-to-Back Ordering
`RendererCleaner` gates culling on `CleanerHelper.NeedsSync` (32-bit dirty-word scans), queries `RenderBVHHelper` for visible anchored/sleeping-unanchored candidates, subdivides oversized `Cube`/`Plane` bounds into frustum-culled temporary `RenderECSStorage` sub-parts, and sorts strictly **front-to-back (`ForwardZ - Radius` ascending)** via `CleanerHelper.SortAscendingByDepth`.

### 3. Untextured vs. Textured Cost & Texture Cache
- **Untextured** triangles write a constant `PackedColor` `u32` (writing single-triangle opaque `FullCover` tiles directly into `BandPixelBuf` without copying through `TilePixelBuf`), take half the buffer stride (`32B` vs `64B`), and skip UV interpolation during polygon clipping.
- **Textured** triangles precompute multi-tile `1/Z` and `UV/Z` plane gradients once per binned triangle, use a 4-corner bilinear fast path on shallow-perspective `FullCover` tiles (4 divisions per tile instead of 32), run hoisted 4×-unrolled spans, and sample a `64×64` pre-shaded buffer from `TileRasterizerMath`'s **16-slot clock-LRU cache** (`GetShadedTexture`, with inline SWAR shading for tiny partial cache misses to prevent 4,096-texel thrashing).

### 4. Horizontal Band Partitioning, Dirty-Y Sky Skip & Buffer Pooling
- `PartitionWorkerBands` tracks previous-frame dirty Y bounds (`PrevDirtyMinY..PrevDirtyMaxY`) so unchanged top/bottom sky rows are skipped completely (eliminating redundant sky clears and `WritePixelsBuffer` uploads with zero ghosting), and snaps interior splits to `TILE_SIZE` multiples on tall viewports.
- `ScatterDualChunksToWorkers` caches packed worker-range tags across Pass 1/Pass 2, coalesces contiguous runs for both untextured and textured streams, and reuses 4 KB-bucketed slice buffers; `ParallelWorker` maintains a 4-slot exact-size band buffer pool (matching `EditableImage:WritePixelsBuffer`'s exact-length contract) and lazy-allocates Pass-1 staging buffers.

### 5. Zero-Overhead Tunable Configuration (`src/shared/Configs/RenderConfig.luau`)
All tunable capacities and heuristics are centralized in `RenderConfig.luau` (re-exported via `SystemsConfigs`) and cached once at module load into `const SCREAMING_SNAKE_CASE` bindings so hot loops incur zero runtime lookup overhead:
- **Viewport & Recovery:** `RenderWidth`, `RenderHeight`, `RenderTotalPixels`, `RendererScreenGuiName`, `RendererImageLabelName`, `UpscaleHysteresisPixels`, `FrameInFlightTimeout`.
- **Staging & Clip Buffers:** `ActorCount`, `MaxWorkerSlots`, `WorkerBufferMultiplier`, `RenderBufferLayoutSize`, `UntexturedBufferLayoutSize`, `MinRenderStagedCapacity`, `MinWorkerStagedTriangles`, `StagedTriangleCapacity`, `WorkerStagedTriangleCapacity`, `MaxClipPolygonVertices`, `ClipScratchBufferBytes`, `MaxShapeVertices`.
- **Tile & Span Rasterizer:** `RasterTileSize`, `MaxTileBinEntries`, `SpanFarSubdivisionPixels`, `SpanNearSubdivisionPixels`, `SpanPerspectiveSlopeThreshold`.
- **Band & Stage Heuristics:** `StageWeightedMinEntities`, `StageFirstWorkerShare`, `ParallelStageEntityThreshold`, `UntexturedRowSpanWeight`, `UntexturedRowBaseCost`, `TexturedRowSpanWeight`, `TexturedRowBaseCost`, `EmptyRowWorkDivisor`, `AdaptiveBandGain`, `AdaptiveBandErrorClamp`, `AdaptiveBandMinWeight`, `AdaptiveBandMaxWeight`.
- **Textures & Shape Meshes:** `TextureSize`, `TextureStudsPerTile`, `MaxTextureTileRepeat`, `MaxTextureRegistryId`, `ShadedTextureCacheSlots`, `ShadedTextureSlotBytes`, `TextureSyncBroadcastFrames`, `SphereLatitudeRings`, `SphereLongitudeSegments`, `CylinderSegments`.
- **Lighting, Clipping & Culling:** `ClearColorR`, `ClearColorG`, `ClearColorB`, `SunDirection`, `AmbientLight`, `MinTriangleArea`, `RenderNearClip`, `RenderFarClip`, `GuardBandScale`, `CullingReferenceFOV`, `CullingPaddingAmount`, `CullingBaseTanY`, `CullingBaseBackPadding`, `CullingRadiusPaddingFactor`, `CullingNearClip`, `CullingFarClip`, `OccluderInscribedRadiusFactor`, `OccluderMinProjectedRadius`, `ObserverHeartbeatInterval`, `ObserverMinPositionDeltaSq`, `ObserverMinLookDeltaSq`, `ObserverMinFovDelta`.
- **Cleaner & Render BVH:** `CleanerTickInterval`, `CleanerPlayerMoveThreshold`, `CleanerDefaultMeanPartSize`, `CleanerSortStackDepth`, `CleanerInsertionSortThreshold`, `SubdividePlaneTriggerMultiplier`, `SubdividePlaneMaxAxisSplits`, `SubdivideCubeTriggerMultiplier`, `SubdivideCubeMaxAxisSplits`, `SubdivideAxisMinMultiplier`, `RenderBVHNodeMultiplier`, `RenderBVHDynamicDemoteBudget`.
