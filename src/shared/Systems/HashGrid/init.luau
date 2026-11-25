--!strict
--!native
--!optimize 2

--[=[
	@class HashGrid
	OOP sparse spatial hash-grid voxelizer that partitions alive ECS entities into fixed-size
	world-grid Box tables. Each Box table owns a u32 voxel Bitfield buffer where bits 0..15
	store the ECS EntityId first and bits 16..31 store the packed VoxelData.
]=]

-- Services --
local ReplicatedStorage = game:GetService("ReplicatedStorage")

-- Libraries --
local SharedFolder = ReplicatedStorage:WaitForChild("Shared")
local ConfigsFolder = SharedFolder:WaitForChild("Configs")
local SystemsFolder = SharedFolder:WaitForChild("Systems")

local HashGridConfigs = require(ConfigsFolder:WaitForChild("HashGridConfigs"))
local EcsConfigs = require(ConfigsFolder:WaitForChild("EcsConfigs"))
local EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
local SettingsComponent = require(SystemsFolder:WaitForChild("Ecs"))
local HashGridVoxelizer = require(script.HashGridVoxelizer)

-- Configs --
local BOX_SIZE = HashGridConfigs.BoxSize
local VOXEL_SIZE = HashGridConfigs.VoxelSize
local VOXELS_PER_AXIS = HashGridConfigs.VoxelsPerAxis
local BOX_BUFFER_BYTE_SIZE = HashGridConfigs.BoxBufferByteSize
local MAX_ENTITIES = EcsConfigs.MaxEntities

-- Packed spatial hash constants (signed 20-bit chunk coords per axis in f64 integer range)
local COORD_BIAS = 524288 -- 2^19
local AXIS_STRIDE = 1048576 -- 2^20
local AXIS_STRIDE_SQ = AXIS_STRIDE * AXIS_STRIDE

export type BoxEntry = HashGridVoxelizer.BoxEntry

-- Tables --
local HashGrid = {}
HashGrid.__index = HashGrid

export type HashGrid = typeof(setmetatable(
	{} :: {
		ClassName: string,
		EcsStorage: EcsTypes.EcsStorageTable?,
		Boxes: { BoxEntry },
		BoxLookup: { [number]: BoxEntry },
		BoxPool: { BoxEntry },
		AcquireBoxCallback: HashGridVoxelizer.AcquireBoxFn,
	},
	HashGrid
))

-- Local Functions --
local function ComputeGridKey(GridX: number, GridY: number, GridZ: number): number
	return (GridX + COORD_BIAS) + (GridY + COORD_BIAS) * AXIS_STRIDE + (GridZ + COORD_BIAS) * AXIS_STRIDE_SQ
end

-- Functions --

-- ============================================================================
-- 1. CONSTRUCTOR & LIFECYCLE
-- ============================================================================

--[=[
	Creates a new HashGrid spatial-grid voxelizer instance.
	@param EcsStorage EcsTypes.EcsStorageTable? -- Default ECS storage used during Rebuild
	@return HashGrid
]=]
function HashGrid.new(EcsStorage: EcsTypes.EcsStorageTable?): HashGrid
	local self = setmetatable({
		ClassName = "HashGrid",
		EcsStorage = EcsStorage,
		Boxes = {} :: { BoxEntry },
		BoxLookup = {} :: { [number]: BoxEntry },
		BoxPool = {} :: { BoxEntry },
		AcquireBoxCallback = nil :: any,
	}, HashGrid)

	self.AcquireBoxCallback = function(GridX: number, GridY: number, GridZ: number): BoxEntry
		local Key = ComputeGridKey(GridX, GridY, GridZ)
		local Existing = self.BoxLookup[Key]
		if Existing ~= nil then
			return Existing
		end

		local MinX = GridX * BOX_SIZE
		local MinY = GridY * BOX_SIZE
		local MinZ = GridZ * BOX_SIZE
		local MinCorner = Vector3.new(MinX, MinY, MinZ)
		local MaxCorner = Vector3.new(MinX + BOX_SIZE, MinY + BOX_SIZE, MinZ + BOX_SIZE)

		local PooledEntry = table.remove(self.BoxPool)
		local CreatedEntry: BoxEntry
		if PooledEntry ~= nil then
			buffer.fill(PooledEntry.Bitfield, 0, 0, BOX_BUFFER_BYTE_SIZE)
			PooledEntry.GridX = GridX
			PooledEntry.GridY = GridY
			PooledEntry.GridZ = GridZ
			PooledEntry.Min = MinCorner
			PooledEntry.Max = MaxCorner
			PooledEntry.OccupiedCount = 0
			CreatedEntry = PooledEntry
		else
			CreatedEntry = {
				GridX = GridX,
				GridY = GridY,
				GridZ = GridZ,
				Min = MinCorner,
				Max = MaxCorner,
				Bitfield = buffer.create(BOX_BUFFER_BYTE_SIZE),
				OccupiedCount = 0,
			}
		end

		self.BoxLookup[Key] = CreatedEntry
		table.insert(self.Boxes, CreatedEntry)
		return CreatedEntry
	end

	return self
end

--[=[
	Recycles all active Box tables into the internal pool without deallocating their Bitfield buffers.
]=]
function HashGrid:Clear()
	local ActiveBoxes = self.Boxes
	local Pool = self.BoxPool
	for Index = #ActiveBoxes, 1, -1 do
		Pool[#Pool + 1] = ActiveBoxes[Index]
		ActiveBoxes[Index] = nil
	end
	table.clear(self.BoxLookup)
end

--[=[
	Clears active boxes, releases pooled buffers, and detaches ECS storage references.
]=]
function HashGrid:Destroy()
	table.clear(self.Boxes)
	table.clear(self.BoxLookup)
	table.clear(self.BoxPool)
	self.EcsStorage = nil
end

-- ============================================================================
-- 2. REBUILD & SPATIAL VOXEL QUERIES
-- ============================================================================

--[=[
	Rebuilds the table of spatial Box chunks from alive ECS entities.
	Each overlapped voxel inside a Box's u32 Bitfield buffer is populated with:
	  - bits 0..15  : ECS EntityId (first in the bitfield)
	  - bits 16..31 : VoxelData (occupied flag + local voxel coordinates)

	@param EcsStorage EcsTypes.EcsStorageTable? -- Optional override ECS storage
	@param EntityLimit number? -- Optional upper entity slot bound (defaults to EcsConfigs.MaxEntities)
	@return { BoxEntry } -- Rebuilt array of active Box tables
]=]
function HashGrid:Rebuild(EcsStorage: EcsTypes.EcsStorageTable?, EntityLimit: number?): { BoxEntry }
	self:Clear()

	local Storage = EcsStorage or self.EcsStorage
	if Storage == nil then
		return self.Boxes
	end

	local SettingsBuffer = Storage.Settings
	local PositionBuffer = Storage.Position
	local SizeBuffer = Storage.Size
	local DirectionBuffer = Storage.Direction
	local MaxSlot = EntityLimit or MAX_ENTITIES
	local AcquireFn = self.AcquireBoxCallback

	for EntityId = 1, MaxSlot do
		if not SettingsComponent.IsAlive(EntityId, SettingsBuffer) then
			continue
		end

		HashGridVoxelizer.VoxelizeEntity(EntityId, PositionBuffer, SizeBuffer, DirectionBuffer, AcquireFn)
	end

	return self.Boxes
end

--[=[
	Looks up an active Box table by chunk grid coordinates (GridX, GridY, GridZ).
	@param GridX number
	@param GridY number
	@param GridZ number
	@return BoxEntry?
]=]
function HashGrid:GetBoxAtGrid(GridX: number, GridY: number, GridZ: number): BoxEntry?
	return self.BoxLookup[ComputeGridKey(GridX, GridY, GridZ)]
end

--[=[
	Reads the raw u32 voxel bitfield at a world-space position (0 if empty or outside active boxes).
	@param WorldPosition Vector3
	@return number
]=]
function HashGrid:ReadVoxelAtWorldPosition(WorldPosition: Vector3): number
	local GlobalX = math.floor(WorldPosition.X / VOXEL_SIZE)
	local GlobalY = math.floor(WorldPosition.Y / VOXEL_SIZE)
	local GlobalZ = math.floor(WorldPosition.Z / VOXEL_SIZE)

	local GridX = math.floor(GlobalX / VOXELS_PER_AXIS)
	local GridY = math.floor(GlobalY / VOXELS_PER_AXIS)
	local GridZ = math.floor(GlobalZ / VOXELS_PER_AXIS)

	local Entry = self.BoxLookup[ComputeGridKey(GridX, GridY, GridZ)]
	if Entry == nil then
		return 0
	end

	local LocalX = GlobalX - GridX * VOXELS_PER_AXIS
	local LocalY = GlobalY - GridY * VOXELS_PER_AXIS
	local LocalZ = GlobalZ - GridZ * VOXELS_PER_AXIS
	local ByteOffset = HashGridVoxelizer.GetVoxelByteOffset(LocalX, LocalY, LocalZ)

	return buffer.readu32(Entry.Bitfield, ByteOffset)
end

-- Re-export stateless bitfield helpers on HashGrid for convenient direct access
HashGrid.PackVoxelData = HashGridVoxelizer.PackVoxelData
HashGrid.PackBitfield = HashGridVoxelizer.PackBitfield
HashGrid.ReadEcsId = HashGridVoxelizer.ReadEcsId
HashGrid.ReadVoxelData = HashGridVoxelizer.ReadVoxelData
HashGrid.UnpackVoxelData = HashGridVoxelizer.UnpackVoxelData
HashGrid.GetVoxelByteOffset = HashGridVoxelizer.GetVoxelByteOffset

return HashGrid
