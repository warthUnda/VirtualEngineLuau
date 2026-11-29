# VirtualEngine: Parallel Software Renderer & Data-Oriented Systems Engine

## Overview
- **Target Platform:** Roblox / Luau Native Compilation (`--!strict`, `--!native`, `--!optimize 2`)
- **Memory Model:** Contiguous `buffer`-backed Entity Component System (ECS), buffer-backed BVH trees, and zero-allocation hot loops
- **Parallel Rendering:** Dual-stream (`32B` untextured / `64B` perspective-correct textured) tile rasterizer + parallel Y-band billboard `QuadRenderer` with direct worker `EditableImage:WritePixelsBuffer` uploads and dirty-sky scanline skipping
- **Dual-Mode Execution (`EcsConfigs.ReplicationEnabled`):** Supports both standalone client `Workspace` ingestion (`false`) and server-authoritative frustum-culled binary delta streaming (`true`)

---

## System & SubSystem Directory

### Core Engine Pillars (`src/shared/Systems/`)
| System | Documentation / Entry | Highlights |
| :--- | :--- | :--- |
| **Software Renderer & Sprites** | [`Render.md`](file:///C:/Users/Startklar/Documents/Development/Other/VirtualEngine/src/shared/Systems/Render/Render.md) | SAH `EntityBvh` culling, front-to-back virtual plane subdivision, `32x32` tile binning, perspective-correct `8x8` affine sub-spans, planar `Shadows`, `Night` RGB lighting, and parallel Y-band `QuadRenderer`. |
| **Contiguous ECS** | [`init.luau`](file:///C:/Users/Startklar/Documents/Development/Other/VirtualEngine/src/shared/Systems/Ecs/init.luau) | `Settings` bitfield packing `ALIVE`, `SHOULD_RENDER`, `HAS_OOP`, `SHAPE_ID` (`4b`), `TEXTURE_ID` (`8b`), and `OOP_ID` (`10b`) with O(1) free-slot recycling and dirty/version tracking. |
| **Buffer Triangle BVH** | [`Bvh.md`](file:///C:/Users/Startklar/Documents/Development/Other/VirtualEngine/src/shared/Systems/Bvh/Bvh.md) | Zero-table `32B`-node / `48B`-triangle flat-buffer median-split BVH with iterative near-child-first Möller-Trumbore raycasting (`BVH.BuildFromStorage`, `BVH.raycast`). |
| **Spatial HashGrid** | [`init.luau`](file:///C:/Users/Startklar/Documents/Development/Other/VirtualEngine/src/shared/Systems/HashGrid/init.luau) | Contiguous spatial hash grid for fast broadphase neighborhood queries. |
| **ControllerTheory** | [`ControllerTheory.md`](file:///C:/Users/Startklar/Documents/Development/Other/VirtualEngine/src/shared/Systems/ControllerTheory/ControllerTheory.md) | Closed-loop 60 FPS PD + ceiling-probe budget controller driving `RenderingRep` (aspect-preserving resolution scale) and `AtmosphereShadowRep` (`Shadows` + `SkyOcclusion` budgets). |
| **Binary Delta Replication** | [`Replication.md`](file:///C:/Users/Startklar/Documents/Development/Other/VirtualEngine/src/shared/Systems/Replication/Replication.md) | Per-viewer frustum/occluder culling and `ReplicationCodec` (`24B` `[Right, Up]` basis + `0x20` handedness bit, zero `EventBus`). |

### Engine SubSystems (`src/shared/SubSystems/`)
- **`Camera/`**: First-person / orbital camera controller and `CameraStore`.
- **`Player/`**: Raycast-based local player movement/collision (`init.luau`, `Collision.luau`) + multiplayer `PlayerService/` (`20B` state sync & `OopLinker` binding).
- **`GameObject/`**: `SpriteGameObject` procedural/asset billboard sprites rendered in parallel by `QuadRenderer`.
- **`OopLinker/`**: O(1) `AllocatedFlags` + `EntityIdByOopId` bridge between pure ECS buffers and Luau OOP objects.
- **`Box/`**: Spatial box query helpers.

---

## Automated Verification & Build

- **Server TestEZ Runner:** [`TestRunner.server.luau`](file:///C:/Users/Startklar/Documents/Development/Other/VirtualEngine/src/server/Tests/TestRunner.server.luau)
  - Specs: [`EcsAndOop.spec.luau`](file:///C:/Users/Startklar/Documents/Development/Other/VirtualEngine/src/server/Tests/Specs/EcsAndOop.spec.luau), [`SpatialSystems.spec.luau`](file:///C:/Users/Startklar/Documents/Development/Other/VirtualEngine/src/server/Tests/Specs/SpatialSystems.spec.luau), [`RenderAndSprites.spec.luau`](file:///C:/Users/Startklar/Documents/Development/Other/VirtualEngine/src/server/Tests/Specs/RenderAndSprites.spec.luau), [`ControllerTheory.spec.luau`](file:///C:/Users/Startklar/Documents/Development/Other/VirtualEngine/src/server/Tests/Specs/ControllerTheory.spec.luau), [`ReplicationAndSecurity.spec.luau`](file:///C:/Users/Startklar/Documents/Development/Other/VirtualEngine/src/server/Tests/Specs/ReplicationAndSecurity.spec.luau)
- **Security Review Board:** [`HUMAN_REVIEW_BOARD.md`](file:///C:/Users/Startklar/Documents/Development/Other/VirtualEngine/HUMAN_REVIEW_BOARD.md)

```bash
rojo build default.project.json -o "RobloxProjects.rbxlx"
```
