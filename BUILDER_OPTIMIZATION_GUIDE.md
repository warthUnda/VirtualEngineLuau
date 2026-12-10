# VirtualEngine Scene & Builder Optimization Guide

Practical scene-building rules and Studio plugin workflow tailored to `VirtualEngine`'s parallel software tile rasterizer (`800×600` ceiling, `35 FPS` cadence), 32-byte pure-AABB fast paths, SAH `EntityBvh`, dominant-occluder culling, planar shadow system, and strip-inline billboard `QuadRenderer`.

---

## Quick Checklist

- [ ] Use the **VirtualEngine Builder Optimizer** Studio plugin (`plugin/VirtualEngineBuilderOptimizer.rbxm`) to inspect diagnostics, toggle hidden faces with through-walls X-ray preview, and apply one-click optimizations.
- [ ] Keep architectural cubes axis-aligned (`Orientation = 0, 0, 0`) to stay on the 32-byte pure-`IsAabb` fast path across culling, organizing, staging, and shadows.
- [ ] Set `VisibleFaces` / `FaceMask` attributes on cubes to cull permanently hidden faces (e.g., `"Top"` on floors, omitting `Bottom` on grounded blocks, or running **Auto-Cull Covered Neighbor Faces**).
- [ ] Set `ShadowToggle = false` (or `CastShadow = false`) on floors, roofs, buried blocks, and decorative trim that should not cast planar shadows.
- [ ] Build major sightline blockers as thick solid blocks, not thin hollow shells.
- [ ] Merge coplanar/stacked parts and delete hidden interior geometry.
- [ ] Chunk massive floors/walls into medium slabs (`~24–48` studs) and use `Plane` for flat surfaces.
- [ ] Keep flat colors (`32B`) for small/distant/trim parts and reuse a very tight `(Texture, Color)` palette (`4` cached shaded slots per worker VM).
- [ ] Keep decorative floor trim, steps, and curbs `< 1.2` studs tall so they automatically skip shadow casting.
- [ ] Keep shadow-receiving ground surfaces large and continuous rather than fragmented tile mosaics.
- [ ] Leave all static geometry `Anchored = true`.
- [ ] Reserve `Sphere` and `Cylinder` meshes for hero objects; keep `SpriteGameObject` billboard bounds tightly cropped.

---

## Studio Plugin Workflow (`VirtualEngine Builder Optimizer`)

Install [plugin/VirtualEngineBuilderOptimizer.rbxm](plugin/VirtualEngineBuilderOptimizer.rbxm) into `%LOCALAPPDATA%\Roblox\Plugins\` and open **Plugins → VirtualEngine → Builder Optimizer**.

- **Through-Walls X-Ray Face Visualizer (`CoreGui`):** Displays culled faces in red (`BoxHandleAdornment` + `SurfaceGui` badge) with `AlwaysOnTop = true` so hidden faces remain visible through walls without modifying or polluting `workspace`. Switch between `Selected`, `All Scene`, and `Off` scopes anytime.
- **Hover-to-Highlight:** Hovering any face button (`Front (-Z)`, `Back (+Z)`, `Top (+Y)`, `Bottom (-Y)`, `Right (+X)`, `Left (-X)`) highlights that exact face in 3D with a floating label through walls so you never have to guess part orientation.
- **One-Click Actions (Undo/Redo Safe via `ChangeHistoryService`):**
  - Per-face visibility toggles, presets (`All (6)`, `Floor (Top)`, `No Bottom`, `Ceiling`, `Sides Only`, `None (0)`), and **Auto-Cull Covered Neighbor Faces** (spatially probes touching opaque solid blocks).
  - **Cast Planar Shadows** (`ShadowToggle` + `Part.CastShadow`), **Static Geometry** (`Anchored`), **Snap Axis-Aligned (`0, 0, 0`)**, **Strip Textures → Flat Color (32B)**, **Engine Shape Override** (`Auto`, `Cube`, `Plane`, `Wedge`, `Sphere`, `Cylinder`), and **Reset All Overrides**.
- **Live Diagnostic Badges:** Flags rotated OBBs, active face counts, `Flat 32B` vs. `Textured 64B`, auto-skipped shadows (`< 1.2` height / `> 150` footprint), thin occluders (`< 1.5` studs on large walls), and oversized chunks (`> 48` studs).

---

## Detailed Guidelines

### 1. Keep Cubes Axis-Aligned (`Orientation = 0, 0, 0`) — 32B Pure-AABB Fast Path
- **Engine Path:** `SettingsComponent` (`IsAabb` bit `6`), `Renderer.SyncPrepScene`, `WorkerItemOrganizer.OrganizeItems`, `RenderAabbStageHelper.StageAabbCubeEntity`, `EntityBvh`, `ViewCullingHelper`, and `Shadows` (`ShadowsRayHelper`, `ShadowsPrecomputeHelper`, `ShadowsHullHelper`, `ShadowsMath`).
- **Why:** Parts with `Right = (1, 0, 0)`, `Up = (0, 1, 0)`, and `Look = (0, 0, -1)` set bit `6` (`IsAabb`) in `Settings` and bypass `36B` `Direction` buffer reads and cross-VM copies across the entire render and shadow pipeline.
- **Impact:** Pure-AABB scenes stream `0` bytes of `Direction` data to parallel workers, stage directly through `RenderAabbStageHelper` with cached `PackIdentityCubeFace` lighting, and emit closed-form 4/6-vertex shadow silhouettes without `ConvexHull(8)`. Even a `0.1°` rotation drops a part onto the rotated-OBB path. Use the plugin's **Snap Axis-Aligned (`0, 0, 0`)** button to fix accidental tilts.

### 2. Use the 6-Bit Cube `FaceMask` / `VisibleFaces` Attributes
- **Engine Path:** `EcsBitfieldHelper.ResolvePartFaceMask`, `RenderAabbStageHelper.StageAabbCubeEntity`, `RenderCubeStageHelper.StageCubeEntity`, `WorkerItemOrganizer.OrganizeItems`.
- **Why:** Bits `15..20` of `Settings` (`u32`) encode 6 per-face visibility bits matching Roblox `Enum.NormalId`:
  - `Front` (`-Z`, `0x01`), `Back` (`+Z`, `0x02`), `Top` (`+Y`, `0x04`), `Bottom` (`-Y`, `0x08`), `Right` (`+X`, `0x10`), `Left` (`-X`, `0x20`).
  - Disabled faces skip both triangle emission **and** `1 / Z` vertex projection; `FaceMask = 0` skips the cube before worker organization.
- **Studio Attributes Supported (in resolution priority order):**
  1. `FaceMask` (number): integer bitmask `0..63` (`63` = all 6 faces).
  2. `VisibleFaces` (string): e.g. `"Top"`, `"Top, Right"`, `"Front, Back, Top, Right, Left"` (also accepts `Upper`, `Lower`, `+X/-X/+Y/-Y/+Z/-Z`, `All`, `None`).
  3. Per-face booleans: `FaceFront`, `FaceBack`, `FaceTop`, `FaceBottom`, `FaceRight`, `FaceLeft` (set `false` to disable).
- **Tip:** Use the Studio plugin's **Auto-Cull Covered Neighbor Faces** or face presets (`Floor (Top)`, `No Bottom`, `Sides Only`)—the plugin writes clean `VisibleFaces` strings and clears stale `FaceMask`/`Face*` attributes automatically.

### 3. Control Shadow Casters & Receivers Through `ShadowToggle` & Part Dimensions
- **Engine Path:** `EcsBitfieldHelper.ResolvePartCastShadow`, `ShadowsMath.CollectVisibleCasters`, `ShadowsMath.PopulateCasterContext`, `ShadowsPrecomputeHelper.FindReceivers`.
- **Why:**
  - Setting `ShadowToggle = false` (or `CastShadow = false` attribute / `BasePart.CastShadow = false`) clears bit `21` of `Settings` (`CastShadowMask`), skipping the part in $O(1)$ before distance (`ShadowDistance = 180`), caster cap (`ShadowMaxCasters = 64`), extent checks, receiver raycasts, or hull projection.
  - Parts with vertical extent **`< 1.2` studs** (`MIN_CASTER_HEIGHT`) or horizontal footprint **`> 150` studs** (`MAX_CASTER_FOOTPRINT`) are also automatically skipped as shadow casters.
  - Each caster probes and clips against up to `RenderConfig.ShadowMaxReceivers` (`8`) distinct ground receiver planes within `ShadowMaxCastDistance` (`64` studs).
- **Impact:** Set `ShadowToggle = false` on ground slabs, ceilings, interior trim, and parts flush inside terrain/buildings. Build shadow-receiving floors from fewer continuous slabs instead of fragmented tile mosaics.

### 4. Build Thick Solid Occluders (Not Thin Hollow Shells)
- **Engine Path:** `ViewCulling.PrepassDominantOccluder`, `ViewCulling.PrepareFrontToBack`, `TileEntryEvalHelper.RasterizeTileChain`.
- **Why:** The dominant occluder pass scores candidates using `math.min(SizeX, SizeY, SizeZ) * 0.32` (`OccluderInscribedRadiusFactor`).
- **Impact:** A thin `100 × 20 × 0.5` wall has `min = 0.5` and will never qualify as a dominant occluder. Making major sightline-blocking buildings, walls, and cliff blocks thick on all 3 axes lets `ViewCulling` cull entire areas behind them *before* staging/binning, and maximizes `FullCover` / Early-Z (`TileMinZ`) rejection inside `32×32` tiles.

### 5. Merge Adjacent Parts & Remove Hidden Interior Geometry
- **Engine Path:** `EntityBvh`, `ViewCulling`, `WorkerItemOrganizer`, `TileBinningHelper`.
- **Why:** Every separate part pays 1 BVH leaf, 1 depth-sort entry, 1 Y-band organization pass, and 2–6 staged/binned triangles—even when fully obscured behind another wall (Early-Z only skips pixel shading, not staging/binning).
- **Impact:** Merging 10 coplanar wall bricks into 1 cube cuts culling, staging, binning, and shadow work for that wall by **10×**. Remove parts buried inside solid geometry and avoid overlapping coplanar faces.

### 6. Chunk Massive Floors/Walls (`~24–48` Studs) & Use `Plane` Where Flat
- **Engine Path:** `ViewCullingHelper.ExpandMassiveCandidates`, `EcsStorageHelper.GetShapeLayout`.
- **Why:** Oversized parts (`> 3×` mean visible part size for `Plane`, `> 12×` for `Cube`) trigger per-frame virtual subdivision into up to `36` (`6×6`) or `8` (`2×2×2`) virtual sub-cells every frame.
- **Impact:** Splitting huge baseplates and long walls into medium chunks (`~24–48` studs) avoids per-frame subdivision overhead, improves BVH frustum culling, and tightens tile Early-Z rejection. For purely flat surfaces (ground, ceilings, backdrops), prefer `Plane` (`Shape = "Plane"` or `CollectionService` `"Plane"` tag → `ShapeId = 4`, 2 triangles) over `Cube` (up to 6 visible triangles).

### 7. Use Flat Colors Strategically & Reuse a Tight `(Texture, Color)` Palette
- **Engine Path:** `RenderConfig` (`UntexturedRowSpanWeight = 1` vs. `TexturedRowSpanWeight = 2.6`, `ShadedTextureCacheSlots = 4`), `TileTextureCache`.
- **Why:**
  - Untextured triangles use `32B` records and skip perspective `u/z, v/z` span divides and texel fetches (~2.6× cheaper per scanline than textured `64B` triangles).
  - `TileTextureCache` caches **`4`** (`ShadedTextureCacheSlots`) pre-shaded `(Texture, Color)` pairs per parallel worker VM.
- **Impact:** Keep trim, distant scenery, and small details untextured (use the plugin's **Strip Textures → Flat Color (32B)** action). On textured surfaces, reuse a tight set of `(Texture, Color)` combinations per screen band so the 4-slot per-worker Clock-LRU cache does not thrash.

### 8. Keep Static Geometry `Anchored = true`
- **Engine Path:** `EcsStorageHelper.UpdateMovingParts`, `EntityBvh.Update`, `Shadows.Stage`.
- **Why:** Unanchored/moving parts increment `MutationRevision` and per-slot `VersionBuffer`, preventing the $O(1)$ `"Clean"` BVH skip and forcing per-frame shadow hull/receiver re-bakes.
- **Impact:** Anchor every non-dynamic part so both `EntityBvh` and `Shadows` stay on their cached fast paths.

### 9. Reserve Spheres/Cylinders for Hero Objects; Keep Sprite Bounds Tight
- **Engine Path:** `RenderAabbStageHelper`, `RenderCubeStageHelper`, `RenderShapeStageHelper`, `ShadowsHullHelper`, `TileRasterizerMath.RasterizeBandDual`.
- **Why:**
  - `Cube` (`8` verts) uses specialized AABB/cube fast paths, whereas `Sphere` (`100` verts at `8×14`) and `Cylinder` (`32` verts at `16` segments) run through the generic mesh stager and project significantly more vertices during shadow hull construction.
  - `SpriteGameObject` billboards are cheap screen-aligned quads, **but** any `32`-row tile strip overlapped by a sprite allocates/exports `StripZBuf` (`ExportZ = true`), which disables direct-to-band `FullCover` tile writes on those overlapped strips.
- **Impact:** Use axis-aligned cubes for structure, reserve spheres/cylinders for close-up focal pieces, and keep billboard sprites tightly cropped vertically (no oversized transparent margins) for foliage, lamps, and distant props.
