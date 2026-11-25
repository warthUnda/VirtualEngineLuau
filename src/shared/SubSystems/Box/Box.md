# Box Query System — Architecture & Optimization Notes

## Scope
- `src/shared/SubSystems/Box/init.luau`
- Upstream Dependencies: `src/shared/Systems/HashGrid/`, `src/shared/Configs/HashGridConfigs.luau`

---

## Implemented Optimizations & Fixes

1. **Frozen Read-Only Result Proxies (`1.1`):**
   - `GetPartsInBox` and `GetPartsInBounds` maintain separate pre-allocated backing arrays (`BoxBackingIds`, `BoundsBackingIds`), each exposed through a `table.freeze` metatable proxy (`__index`, `__len`, `__iter`, and `__newindex` error guard).
   - Calling `GetPartsInBounds` no longer overwrites the table view returned by `GetPartsInBox`, and external callers cannot mutate internal backing arrays.

2. **Full 15-Axis OBB SAT Parity (`1.2`):**
   - `Box.GetPartsInBox` evaluates all 3 OBB local-axis slabs (`LimitRight`, `LimitUp`, `LimitLook`) plus all 9 `WorldAxis × ObbAxis` cross-product edge axes (`LimitExR..LimitEzL`), matching `HashGridVoxelizer.VoxelizeEntity` exactly.

3. **Direct Vector-Part Signature With Zero `CFrame` Usage (`1.3`):**
   - `Box.GetPartsInBox(Position, RightVector, UpVector, LookVector, Size, HashGrid)` takes vector components directly with zero `CFrame` construction or Euler degree/radian trigonometry.

4. **Entity Capacity Diagnostic Warning (`1.4`):**
   - `IsEntitySeenOrInvalid` emits a one-time `warn(...)` if an encountered `EcsId` exceeds the supported register capacity (`REGISTER_ENTITY_CAP`).

5. **`BoxCount == 0` Early-Out, `LastEcsId` Run-Skipping & Register Bitmasks (`2.1` & `2.2`):**
   - Exits immediately in $O(1)$ when `HashGrid.BoxCount == 0` or dimensions/range are non-positive.
   - Replaces the `SeenStamps` buffer and `QueryStamp` counter with two CPU-register `u32` bitmasks (`SeenLow`, `SeenHigh`) supporting `EcsId` `1..64` with zero buffer reads/writes.
   - Checks `EcsId == LastEcsId` and `IsEntitySeenOrInvalid` **before** running per-voxel SAT / sphere distance math, skipping geometric tests across contiguous voxels of already-recorded entities.

6. **Axis-Aligned Fast Path & Hoisted `Y`-Row Cross-Axis Pruning (`2.3`):**
   - Splits axis-aligned box queries into a branch-free buffer scan and hoists `LimitExR`, `LimitExU`, and `LimitExL` into the `LocalY` loop for oriented box queries.

7. **Shared Local Helpers (`3.2`):**
   - Consolidates proxy creation (`CreateReadOnlyView`), coarse grid clamping (`ComputeGridBounds`), local voxel span clamping (`ClampLocalVoxelSpan`), and bitmask deduplication (`IsEntitySeenOrInvalid`, `CommitSeenEntity`) into file-private `local function`s.
