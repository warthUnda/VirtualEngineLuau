# Triangle BVH System (`src/shared/Systems/Bvh/`)

## Buffer Layout (`TriangleBvhHelper.luau`, `init.luau`)

- **Flat Node Buffer (`32` bytes/node)**:
  - `0..11`: `MinX, MinY, MinZ` (`f32x3`)
  - `12..23`: `MaxX, MaxY, MaxZ` (`f32x3`)
  - `24..27`: `LeftOrFirst` (`u32`, left child node index when `Count == 0`, first triangle index when `Count > 0`)
  - `28..31`: `Count` (`u32`, `0` for internal nodes, `> 0` for leaves)
- **Flat Triangle Buffer (`48` bytes/triangle)**:
  - `0..11`: `V0` (`Ax, Ay, Az`)
  - `12..23`: `Edge1` (`B - A`)
  - `24..35`: `Edge2` (`C - A`)
  - `36..47`: `UnitNormal` (`Nx, Ny, Nz`)

## Public API
- `BVH.BuildFromStorage(Storage, EntityCount)` — zero-table direct world-triangle extraction from ECS buffers.
- `BVH.Build(Triangles)` — backward-compatible array builder.
- `BVH.raycast(Root, Origin, Direction, MaxDistance)` / `BVH.Raycast(...)` — iterative stack traversal ordered near-child-first with inline Möller-Trumbore intersection and a 4-slot reusable hit ring.
