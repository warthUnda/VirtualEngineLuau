# Render System (`src/shared/Systems/Render/`)

## Pipeline Stages

1. **SAH Frustum Culling & Virtual Subdivision (`Core/EntityBvh.luau`, `Core/ViewCulling.luau`)**:
   - Incremental SAH BVH frustum query (`EntityBvh.Cull`) preserves `CullBvh.Visible` for `Shadows.Stage`.
   - `ViewCulling.PackFrontToBack` filters behind-dominant-occluder entities, virtually subdivides camera-spanning `Plane` surfaces (`<= 16`), and sorts front-to-back (`1/Z` early-Z maximize).
2. **Dual-Stream Geometry & Shadow Staging (`Controller/RenderEntityStageHelper.luau`, `Controller/RenderCubeStageHelper.luau`, `Controller/Shadows.luau`)**:
   - Dedicated inline cube fast-path (`IsIdentityAxis` view-column shortcut, Cohen-Sutherland 6-plane outcode trivial-accept/reject, sub-pixel screen cull).
   - Emits `32B` untextured and `64B` perspective-correct textured triangle streams, colored by `Night.luau` RGB directional/ambient lighting.
3. **Parallel Billboard Sprite Staging (`QuadRenderer.luau`, `QuadRendererHelper.luau`)**:
   - Projects visible `SpriteGameObject` instances into sorted `56B` flat-buffer records and contributes scanline costs into `RowWorkDiff` so sky-skip dirty tracking never leaves sprite trails.
4. **Adaptive Band Partitioning & Parallel Tile Rasterization (`Controller/WorkerPartitionHelper.luau`, `Core/TileRasterizerMath.luau`, `Worker/ParallelWorker.client.luau`)**:
   - `32x32` tile binning with trivial-accept interior 4-pixel unrolled inner loops, `8x8` affine UV sub-spans, `32x32` Z-order Morton mipmaps, transparent sky clear (`PACKED_CLEAR_COLOR = 0`), parallel Y-band sprite depth-testing, and direct per-worker `EditableImage:WritePixelsBuffer` uploads (zero 8 MB main-thread pixel/Z copy).
