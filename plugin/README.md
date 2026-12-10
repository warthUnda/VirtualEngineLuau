# VirtualEngine Builder Optimizer Plugin

Roblox Studio plugin for optimizing `BasePart`s and `Model`s for `VirtualEngine`'s software tile rasterizer, BVH culling, and planar shadow pipeline.

## Features

- **Hidden Face X-Ray Visualizer (Through Walls):**
  - Renders culled faces in red (`BoxHandleAdornment` + `SurfaceGui`) with `AlwaysOnTop = true` inside `CoreGui`, so hidden faces are clearly visible straight through walls without ever modifying or polluting `workspace`.
  - **Hover-to-Highlight:** Hovering any of the 6 face buttons (`Front (-Z)`, `Back (+Z)`, `Top (+Y)`, `Bottom (-Y)`, `Right (+X)`, `Left (-X)`) lights up that exact face in bright cyan/amber with a floating face label through walls so you never have to guess part orientation.
  - **Scopes:** `Selected` (active selection), `All Scene` (every part in `workspace` with culled faces), or `Off`, plus toggles for `See Through Walls` and `Face Labels`.
- **6-Face Visibility Culling (`VisibleFaces`):**
  - Per-face toggle grid, 1-click presets (`All (6)`, `Floor (Top)`, `No Bottom`, `Ceiling`, `Sides Only`, `None (0)`), and **Auto-Cull Covered Neighbor Faces** (spatially probes touching opaque blocks and hides covered faces automatically).
- **Render & Physics Fast Paths:**
  - **Cast Planar Shadows** (`ShadowToggle` + `Part.CastShadow`, with automatic engine skip detection for `< 1.2` height / `> 150` footprint).
  - **Static Geometry** (`Anchored` toggle for cached BVH/shadows).
  - **Snap Axis-Aligned (`0, 0, 0`)** for `IsAabb` fast-path cubes.
  - **Strip Textures → Flat Color (32B)** to clear `TextureId`/`TextureName`/`TextureUrl` and child `Decal`s.
  - **Engine Shape Override** (`Auto`, `Cube`, `Plane (2 tris)` with `"Plane"` tag, `Wedge`, `Sphere`, `Cylinder`).
- **Reliable Studio UX:**
  - Multi-select & `Model` support with live mixed-state indicators and engine diagnostic badges.
  - Full `ChangeHistoryService` Undo/Redo (`Ctrl+Z` / `Ctrl+Y`) and live Studio Dark/Light theme sync.

## Installation in Roblox Studio

1. **Rebuild (optional, already prebuilt):**
   ```powershell
   rojo build plugin/plugin.project.json -o plugin/VirtualEngineBuilderOptimizer.rbxm
   ```
2. **Install into Roblox Studio's Local Plugins Folder:**
   - In Roblox Studio, open **Plugins → Plugins Folder**, and copy `plugin/VirtualEngineBuilderOptimizer.rbxm` into that folder (or run):
     ```powershell
     New-Item -ItemType Directory -Force "$env:LOCALAPPDATA\Roblox\Plugins" | Out-Null
     Copy-Item "plugin\VirtualEngineBuilderOptimizer.rbxm" "$env:LOCALAPPDATA\Roblox\Plugins\VirtualEngineBuilderOptimizer.rbxm" -Force
     ```
   - Restart Studio (or reload local plugins) and click **Plugins → VirtualEngine → Builder Optimizer**.
