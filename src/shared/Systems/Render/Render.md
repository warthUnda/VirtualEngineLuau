# Software Rasterization & Parallel Rendering Pipeline

## Classification & Domain Terminology
- **Domain:** Real-Time Software 3D Rasterizer & Graphics Engine (Client-Sided)
- **Subsystem:** 2-Pass Parallel Actor Geometry & 2D `32×32` Tile-Based Rasterizer
- **Raster Architecture:** Dual-Stream (`32B` untextured / `64B` textured, aligned) 2D `32×32` L1-Tile Rasterizer with Conservative Tile Hi-Z (`TileMinZ`/`TileMaxZ`) and Direct Per-Band `EditableImage:WritePixelsBuffer` Upload
- **Clipping Model:** 6-Bit Outcode Masked 3D Camera-Space Sutherland-Hodgman Polygon Clipping

---

## Module Layout (`src/shared/Systems/Render/`)

- **Root (`init.luau`):**
  - `init.luau` (`Renderer`) — Renderer lifecycle (`Renderer.New`, `Init`, `DrawFrame`, `Destroy`), viewport aspect syncing, camera/guardband plane caching, synchronous warmup fallback, and 2-pass parallel frame dispatch.
- **Core (`Core/`):**
  - `VerticeFile.luau` — Built-in shape meshes (`0=Cube`, `1=Sphere`, `2=Cylinder`, `3=Triangle`, `4=Plane`), prebuilt `ShapeData`, `MaxShapeVertices`, and ID/name translators (`GetShapeName`, `GetShapeId`, `GetShapeData`).
  - `RenderMath.luau` — Camera-space OBB/vertex projection (`TransformShapeCameraVertices`) and outcode-masked 3D polygon clipper (`ClipAndProjectFace` with `CameraFrame`/`ClipScratch` structs).
  - `MathModule.luau` — Sutherland-Hodgman UV polygon clipper (`ClipPolygonUV`).
  - `TileRasterizerMath.luau` — Unified 2D `32×32` tile binner, 16-slot L1 pre-shaded texture ring cache (`GetShadedTexture`), hoisted untextured/textured rasterizers (`RasterizeUntexturedTile`, `RasterizeTexturedTile`, `DrawPreShadedSpan`), and conservative Tile Hi-Z (`RasterizeBandDual` via `BandRenderInput`, `SpanDrawInput`, `TileTriInput` structs).
  - `BufferHelper.luau` — Preallocated clear template helper (`EnsureClearTemplate`).
- **Controller & Workers (`Controller/`, `Worker/`):**
  - `RenderWorkerGateway.luau` — Self-bootstrapped worker Actor pool (`RenderWorkers` under `LocalPlayer.PlayerScripts`), display GUI/`EditableImage` creation, `BindableEvent` worker return wiring, and direct per-band `EditableImage:WritePixelsBuffer` upload.
  - `RenderEntityStageHelper.luau` — Geometry staging (8-corner cube fast path, OBB all-inside path, and general shape clipping) parameterized via `CameraFrame`, `EntitySlice`, `StageScratch`, and `StageOutput` structs.
  - `WorkerPartitionHelper.luau` — Scanline work recording, adaptive row-band partitioning (`PartitionWorkerBands`, `UpdateAdaptiveBandWeights`), and dual-stream chunk scattering (`ScatterDualChunksToWorkers` via `ScatterRequest`).
  - `ParallelWorker.client.luau` — Parallel `Actor` worker script executing `"Stage Entities"` and `"Execute Rendering"` with reused per-worker struct contexts and zero per-frame band/chunk heap allocations.
- **Texture (`Texture/`):**
  - `TextureTable.luau` — Thread-safe texture registry (`RegisterUrl`, `RegisterEntryWithId`) and nearest-neighbor RGBA resampler (`ResampleTextureBuffer`) decoding assets into `64×64` buffers.

---

## End-to-End Frame Lifecycle

```
EcsStorage (VirtualEngine EcsTypes.EcsStorageTable)
   │
   ▼  [Main.client.luau -> Renderer:DrawFrame(Storage, EntityCount)]
   ├─ EntityCount <= ParallelStageEntityThreshold (default 2000): Single-pass Controller StageEntitiesDual()
   └─ EntityCount >  ParallelStageEntityThreshold: Parallel Pass-1 "Stage Entities" → "StageReturnEvent"
   │
   ▼  WorkerPartitionHelper.PartitionWorkerBands() + ScatterDualChunksToWorkers()
   │
   ▼  [Raster Dispatch] RenderWorkerGateway.DispatchTileBands()
ParallelWorker ("Execute Rendering") → TileRasterizerMath.RasterizeBandDual()
   │  Bins triangles into 32×32 tiles → Hi-Z test → Untex/Tex tile raster → CachedBandSlice
   │  task.synchronize() → TargetEditableImage:WritePixelsBuffer(...) directly in worker
   ▼  "BandReturnEvent" (scalar timings only) → Renderer (handleBandReturned)
```
