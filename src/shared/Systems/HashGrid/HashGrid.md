# HashGrid System — Architecture & Optimization Notes

## Scope
- `src/shared/Systems/HashGrid/init.luau`
- `src/shared/Systems/HashGrid/HashGridVoxelizer.luau`
- `src/shared/Configs/HashGridConfigs.luau`

---

## Implemented Optimizations & Fixes

1. **51-Bit Exact `f64` Chunk Key Packing (`ComputeGridKey`):**
   - Uses signed 17-bit chunk coordinates per axis (`COORD_BIAS = 2^16`, `AXIS_STRIDE = 2^17`, `AXIS_STRIDE_SQ = 2^34` -> `51 <= 53` exact `f64` mantissa bits), eliminating low-bit `GridX` rounding collisions while covering `±1,048,576` studs per axis.
   - Masks signed chunk coordinates (`0x1FFFF`) before prime XOR mixing in `HashSlotIndex`.

2. **Removed Dead `BoxOccupiedCounts` Buffer:**
   - Every chunk allocated via `AcquireBoxIndex` receives at least one occupied voxel before returning, making per-chunk occupied counters redundant. Removing `BoxOccupiedCounts` cuts memory traffic and `Clear()` memset overhead.

3. **Chunk-First Voxelization (`2.1`):**
   - `VoxelizeEntity` iterates `GridZ -> GridY -> GridX` and probes `AcquireBoxIndex` **at most once per chunk** (lazily on the first passing voxel for oriented entities so empty corner chunks are never allocated), reducing hash-table probes by up to `16×` compared to row-first scanning.

4. **Axis-Aligned Entity Fast Path (`2.2`):**
   - Detects axis-aligned basis vectors once per entity (`|vx| + |vy| + |vz| <= 1 + EPSILON` across `Right`, `Up`, `Look`) and fills clamped `[StartZ..EndZ, StartY..EndY, StartX..EndX]` spans directly with zero per-voxel SAT dot/cross checks.

5. **Capacity Guard Warning (`1.4`):**
   - Emits a one-time `warn(...)` when `BoxCount >= MAX_BOXES` so chunk exhaustion is surfaced without per-frame log spam.

---

## Future Enhancement Candidates

- **Multi-Entity Per-Voxel Chains / Bitmasks:** Store a `64`-bit entity mask (`2 × u32`) per voxel while `MaxEntities <= 64` (or a `u16` `NextNodeIndex` chain in `bits 16..31`) if multiple entities sharing the same `4×4×4` boundary voxel must both remain visible simultaneously.
- **Static vs. Dynamic Grid Split:** Persist static anchored map geometry in a static voxel buffer and only clear/re-voxelize moving entities each frame.
