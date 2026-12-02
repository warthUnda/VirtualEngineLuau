# VirtualEngine Scene & Builder Optimization Guide

Practical scene-building rules tailored to `VirtualEngine`'s parallel software tile rasterizer, SAH `EntityBvh`, dominant-occluder culling, planar shadow system, and billboard `QuadRenderer`.

---

## Quick Checklist

- [ ] Keep architectural cubes axis-aligned (`Orientation = 0, 0, 0`).
- [ ] Set `VisibleFaces` / `FaceMask` attributes on cubes to cull permanently hidden faces (e.g., `"Top"` on floors, omitting `Bottom` on grounded blocks).
- [ ] Set `ShadowToggle = false` (or `CastShadow = false`) on floors, roofs, buried blocks, and decorative trim that should not cast planar shadows.
- [ ] Build major sightline blockers as thick solid blocks, not thin hollow shells.
- [ ] Merge coplanar/stacked parts and delete hidden interior geometry.
- [ ] Chunk massive floors/walls into medium slabs (`~24–48` studs) and use `Plane` for flat surfaces.
- [ ] Keep flat colors for small/distant/trim parts and reuse a tight `(Texture, Color)` palette.
- [ ] Keep decorative floor trim, steps, and curbs `< 1.2` studs tall so they skip shadow casting.
- [ ] Keep shadow-receiving ground surfaces large and continuous rather than fragmented tile mosaics.
- [ ] Leave all static geometry `Anchored = true`.
- [ ] Reserve `Sphere` and `Cylinder` meshes for hero objects; use `SpriteGameObject` billboards with tight bounds for foliage/clutter.

---

## Detailed Guidelines

### 1. Keep Cubes Axis-Aligned (`Orientation = 0, 0, 0`)
- **Engine Path:** `RenderCubeStageHelper.StageCubeEntity` and `WorkerItemOrganizer.OrganizeItems`
- **Why:** Both modules execute an `IsIdentityAxis` fast path only when `Right = (1, 0, 0)`, `Up = (0, 1, 0)`, and `Look = (0, 0, -1)`.
- **Impact:** Even a tiny rotation (`0.1°`) drops a cube onto the rotated-OBB path (~15 extra dot products per cube + per-face sun dot lighting instead of cached `PackIdentityCubeFace` lighting). Reserve non-axis-aligned rotations for hero props.

### 2. Build Thick Solid Occluders (Not Thin Hollow Shells)
- **Engine Path:** `ViewCulling.PrepassDominantOccluder`, `ViewCulling.PrepareFrontToBack`, `TileEntryEvalHelper.RasterizeTileChain`
- **Why:** The dominant occluder pass scores candidates using `math.min(SizeX, SizeY, SizeZ) * 0.32`.
- **Impact:** A thin `100 × 20 × 0.5` wall has `min = 0.5` and will never qualify as a dominant occluder. Making major sightline-blocking buildings, walls, and cliff blocks thick on all 3 axes lets `ViewCulling` cull entire areas behind them *before* staging/binning, and maximizes `FullCover` / Early-Z (`TileMinZ`) rejection inside `32×32` tiles.

### 3. Merge Adjacent Parts & Remove Hidden Interior Geometry
- **Engine Path:** `EntityBvh`, `ViewCulling`, `WorkerItemOrganizer`, `TileBinningHelper`
- **Why:** Every separate part pays 1 BVH leaf, 1 depth-sort entry, 1 Y-band organization pass, and 2–6 staged/binned triangles—even when fully obscured behind another wall (Early-Z only skips pixel shading, not staging/binning).
- **Impact:** Merging 10 coplanar wall bricks into 1 cube cuts culling, staging, binning, and shadow work for that wall by **10×**. Remove parts buried inside solid geometry and avoid overlapping coplanar faces.

### 4. Chunk Massive Floors/Walls (`~24–48` Studs) & Use `Plane` Where Flat
- **Engine Path:** `ViewCullingHelper.ExpandMassiveCandidates`
- **Why:** Oversized parts (`> 3×` mean visible part size for `Plane`, `> 12×` for `Cube`) trigger per-frame virtual subdivision into up to `36` (`6×6`) or `8` (`2×2×2`) virtual sub-cells every frame.
- **Impact:** Splitting huge baseplates and long walls into medium chunks avoids per-frame subdivision overhead, improves BVH frustum culling, and tightens tile Early-Z rejection. For purely flat surfaces (ground, ceilings, backdrops), prefer `Plane` (`ShapeId = 4`, 2 triangles) over `Cube` (up to 6 visible triangles).

### 5. Use Flat Colors Strategically & Reuse `(Texture, Color)` Combos
- **Engine Path:** `RenderConfig` (`UntexturedRowSpanWeight = 1` vs. `TexturedRowSpanWeight = 2.6`), `TileTextureCache`
- **Why:**
  - Untextured triangles use `32B` records and skip perspective `u/z, v/z` span divides and texel fetches (~2.6× cheaper per scanline than textured `64B` triangles).
  - `TileTextureCache` caches `ShadedTextureCacheSlots` (`32`) pre-shaded `(Texture, Color)` pairs per parallel worker VM.
- **Impact:** Keep trim, distant scenery, and small details untextured. On textured surfaces, reuse a limited set of color tints so the per-worker Clock-LRU texture cache does not thrash.

### 6. Control Shadow Casters & Receivers Through `ShadowToggle` & Part Dimensions
- **Engine Path:** `EcsBitfieldHelper.ResolvePartCastShadow`, `ShadowsMath.CollectVisibleCasters`, `ShadowsMath.PopulateCasterContext`, `ShadowsPrecomputeHelper.FindReceivers`
- **Why:**
  - Setting `ShadowToggle = false` (or `CastShadow = false` attribute / `BasePart.CastShadow = false`) clears bit `21` of `Settings` (`CastShadowMask`), skipping the part in $O(1)$ before distance/extent checks, caster list slots, receiver raycasts, or hull projection.
  - Parts with vertical extent **`< 1.2` studs** (`MIN_CASTER_HEIGHT`) or horizontal footprint **`> 150` studs** (`MAX_CASTER_FOOTPRINT`) are also automatically skipped as shadow casters.
  - Each caster probes and clips against up to `RenderConfig.ShadowMaxReceivers` (`8`) distinct ground receiver planes.
- **Impact:** Set `ShadowToggle = false` on ground slabs, ceilings, interior trim, and parts flush inside terrain/buildings. Build shadow-receiving floors from fewer continuous slabs instead of fragmented tile mosaics.

### 9. Use the 6-Bit Cube `FaceMask` / `VisibleFaces` Attributes
- **Engine Path:** `EcsBitfieldHelper.ResolvePartFaceMask`, `RenderCubeStageHelper.StageCubeEntity`, `WorkerItemOrganizer.OrganizeItems`
- **Why:** Bits `15..20` of `Settings` (`u32`) encode 6 per-face visibility bits (`Front/+Z = 0x01`, `Back/-Z = 0x02`, `Top/+Y = 0x04`, `Bottom/-Y = 0x08`, `Right/+X = 0x10`, `Left/-X = 0x20`). Disabled faces skip both triangle emission **and** `1 / Z` vertex projection; `FaceMask = 0` skips the cube before worker organization.
- **Studio Attributes Supported:**
  - `VisibleFaces` (string): e.g. `"Top"`, `"Top, Right"`, `"Front, Back, Top, Right, Left"` (also accepts `Upper`, `Lower`, `+X/-X/+Y/-Y/+Z/-Z`, `All`, `None`).
  - `FaceMask` (number): integer bitmask `0..63` (`63` = all 6 faces).
  - Per-face booleans: `FaceFront`, `FaceBack`, `FaceTop`, `FaceBottom`, `FaceRight`, `FaceLeft` (set `false` to disable).

### 7. Keep Static Geometry `Anchored = true`
- **Engine Path:** `EcsStorageHelper.UpdateMovingParts`, `EntityBvh.Update`, `Shadows.Stage`
- **Why:** Unanchored/moving parts increment `MutationRevision` and per-slot `VersionBuffer`, preventing the $O(1)$ `"Clean"` BVH skip and forcing per-frame shadow hull/receiver re-bakes.
- **Impact:** Anchor every non-dynamic part so both `EntityBvh` and `Shadows` stay on their cached fast paths.

### 8. Reserve Spheres/Cylinders for Hero Objects; Keep Sprite Bounds Tight
- **Engine Path:** `RenderCubeStageHelper`, `RenderShapeStageHelper`, `ShadowsHullHelper`, `ParallelWorker.client.luau`
- **Why:**
  - `Cube` (`8` verts) uses a specialized fast path, whereas `Sphere` (`100` verts at `8×14`) and `Cylinder` (`32` verts at `16` segments) run through the generic mesh stager and project significantly more vertices during shadow hull construction.
  - `SpriteGameObject` billboards are cheap screen-aligned quads, **but** any worker Y-band overlapped by a sprite enables `BandZBuf` export (`ExportZ = true`), which disables direct-to-band `FullCover` tile writes in that band.
- **Impact:** Use cubes for structure, reserve spheres/cylinders for close-up focal pieces, and use tightly cropped billboard sprites (no oversized transparent margins) for foliage, lamps, and distant props.
