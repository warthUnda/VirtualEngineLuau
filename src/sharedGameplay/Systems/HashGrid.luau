--!strict
--!native
--!optimize 2

--[=[
	@class HashGridFacade
	Gameplay-facing facade over `Shared.Systems.HashGrid` providing chunk lifecycle
	management, capacity checks, and world-space voxel entity lookups.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const ConfigsFolder = SharedFolder:WaitForChild("Configs")
const SystemsFolder = SharedFolder:WaitForChild("Systems")
const HashGridFolder = SystemsFolder:WaitForChild("HashGrid")

-- Libraries --
const HashGridConfigs = require(ConfigsFolder:WaitForChild("HashGridConfigs"))
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const HashGridSystem = require(HashGridFolder)
const HashGridVoxelizer = require(HashGridFolder:WaitForChild("HashGridVoxelizer"))
const BoxSystem = require(SharedFolder:WaitForChild("SubSystems"):WaitForChild("Box"))

-- Configs --
const MAX_BOXES = HashGridConfigs.MaxBoxes :: number

export type HashGrid = HashGridSystem.HashGrid

-- Tables --
-- the config table is the facade: assign VoxelSize / VoxelsPerAxis from a script, then call Apply()
local HashGrid = HashGridConfigs

-- Functions --

-- ============================================================================
-- 1. LIFECYCLE & REBUILD
-- ============================================================================

--[=[
	Constructs a new buffer-backed `HashGrid` spatial voxelizer instance.

	@param EcsStorage EcsTypes.EcsStorageTable? -- Optional default ECS storage bound for rebuilds.
	@return HashGrid -- Newly constructed spatial grid.
]=]
function HashGrid.New(EcsStorage: EcsTypes.EcsStorageTable?): HashGrid
	return HashGridSystem.new(EcsStorage)
end

--[=[
	Rebuilds the spatial chunk buffers from alive ECS entities.

	@param Grid HashGrid -- Target spatial HashGrid instance.
	@param EcsStorage EcsTypes.EcsStorageTable? -- Optional ECS storage override.
	@param EntityLimit number? -- Optional upper entity slot limit.
	@return number -- Active chunk count after rebuild.
]=]
function HashGrid.Rebuild(Grid: HashGrid, EcsStorage: EcsTypes.EcsStorageTable?, EntityLimit: number?): number
	return Grid:Rebuild(EcsStorage, EntityLimit)
end

--[=[
	Zeroes active chunk slots and voxel data in place without reallocating buffers.

	@param Grid HashGrid -- Target spatial HashGrid instance.
]=]
function HashGrid.Clear(Grid: HashGrid)
	Grid:Clear()
end

--[=[
	Clears active buffers and detaches ECS storage references from `Grid`.

	@param Grid HashGrid -- Target spatial HashGrid instance.
]=]
function HashGrid.Destroy(Grid: HashGrid)
	Grid:Destroy()
end

--[=[
	Returns the edge length of one chunk in studs (`VoxelSize * VoxelsPerAxis`).

	@return number -- Chunk edge length.
]=]
function HashGrid.GetBoxSize(): number
	return HashGridConfigs.VoxelSize * HashGridConfigs.VoxelsPerAxis
end

-- ============================================================================
-- 2. CAPACITY & VOXEL QUERIES
-- ============================================================================

--[=[
	Returns `true` when `Grid` has reached `HashGridConfigs.MaxBoxes`.

	@param Grid HashGrid -- Target spatial HashGrid instance.
	@return boolean -- True when chunk capacity is saturated.
]=]
function HashGrid.IsAtCapacity(Grid: HashGrid): boolean
	return Grid.BoxCount >= MAX_BOXES
end

--[=[
	Returns the number of active populated spatial chunks in `Grid`.

	@param Grid HashGrid -- Target spatial HashGrid instance.
	@return number -- Active chunk count.
]=]
function HashGrid.GetChunkCount(Grid: HashGrid): number
	return Grid.BoxCount
end

--[=[
	Looks up the 1-based chunk index at grid coordinates `(GridX, GridY, GridZ)`.

	@param Grid HashGrid -- Target spatial HashGrid instance.
	@param GridX number -- Chunk grid X index.
	@param GridY number -- Chunk grid Y index.
	@param GridZ number -- Chunk grid Z index.
	@return number -- 1-based chunk index, or `0` if empty.
]=]
function HashGrid.GetBoxIndexAtGrid(Grid: HashGrid, GridX: number, GridY: number, GridZ: number): number
	return Grid:GetBoxIndexAtGrid(GridX, GridY, GridZ)
end

--[=[
	Reads the raw packed `u32` voxel word at `WorldPosition` (`0` when empty).

	@param Grid HashGrid -- Target spatial HashGrid instance.
	@param WorldPosition Vector3 -- World-space query coordinate.
	@return number -- Packed `u32` voxel word.
]=]
function HashGrid.ReadVoxelAtWorldPosition(Grid: HashGrid, WorldPosition: Vector3): number
	return Grid:ReadVoxelAtWorldPosition(WorldPosition)
end

--[=[
	Reads the occupying ECS `EntityId` at `WorldPosition`, or `0` when unoccupied.

	@param Grid HashGrid -- Target spatial HashGrid instance.
	@param WorldPosition Vector3 -- World-space query coordinate.
	@return number -- Occupying 1-based `EntityId`, or `0`.
]=]
function HashGrid.ReadEntityIdAtWorldPosition(Grid: HashGrid, WorldPosition: Vector3): number
	const Word = Grid:ReadVoxelAtWorldPosition(WorldPosition)
	if Word == 0 then
		return 0
	end
	return HashGridVoxelizer.ReadEcsId(Word)
end

--[=[
	Returns `true` when `WorldPosition` falls inside an occupied voxel.

	@param Grid HashGrid -- Target spatial HashGrid instance.
	@param WorldPosition Vector3 -- World-space query coordinate.
	@return boolean -- True when any entity occupies that voxel.
]=]
function HashGrid.IsWorldPositionOccupied(Grid: HashGrid, WorldPosition: Vector3): boolean
	return Grid:ReadVoxelAtWorldPosition(WorldPosition) ~= 0
end

-- ============================================================================
-- 3. SPATIAL PART QUERIES
-- ============================================================================

--[=[
	Returns unique ECS `EntityId`s whose voxels overlap the oriented box given by basis vectors.
	Result is a frozen read-only view reused by the next `GetPartsInBox` call; copy it if you need to keep it.

	@param Grid HashGrid -- Target spatial HashGrid instance.
	@param Position Vector3 -- World-space box center.
	@param RightVector Vector3 -- Unit right basis axis.
	@param UpVector Vector3 -- Unit up basis axis.
	@param LookVector Vector3 -- Unit look basis axis.
	@param Size Vector3 -- Full box dimensions.
	@return { number } -- Frozen read-only view of overlapping `EntityId`s.
]=]
function HashGrid.GetPartsInBox(
	Grid: HashGrid,
	Position: Vector3,
	RightVector: Vector3,
	UpVector: Vector3,
	LookVector: Vector3,
	Size: Vector3
): { number }
	return BoxSystem.GetPartsInBox(Position, RightVector, UpVector, LookVector, Size, Grid)
end

--[=[
	Returns unique ECS `EntityId`s within `Range` studs of `Position`.
	Result is a frozen read-only view reused by the next `GetPartsInBounds` call; copy it if you need to keep it.

	@param Grid HashGrid -- Target spatial HashGrid instance.
	@param Position Vector3 -- World-space query center.
	@param Range number -- Search radius in studs.
	@return { number } -- Frozen read-only view of nearby `EntityId`s.
]=]
function HashGrid.GetPartsInBounds(Grid: HashGrid, Position: Vector3, Range: number): { number }
	return BoxSystem.GetPartsInBounds(Position, Range, Grid)
end

--[=[
	Recomputes the grid layout from the current `VoxelSize` / `VoxelsPerAxis` and rebuilds every live
	grid that has ECS storage bound.
]=]
function HashGrid.Apply()
	HashGridSystem.Reconfigure()
	BoxSystem.Reconfigure()
end
return HashGrid
