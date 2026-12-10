--!strict
--!optimize 2

--[=[
	@class HashGrid
	Buffer-backed sparse spatial hash-grid voxelizer that partitions alive ECS entities
	into contiguous chunk slices inside flat buffers (zero per-box table allocations).
	Each voxel slot is a u32 bitfield where bits 0..15 store the ECS EntityId first
	and bits 16..31 store the packed VoxelData.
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
local VOXEL_SIZE = HashGridConfigs.VoxelSize
local VOXELS_PER_AXIS = HashGridConfigs.VoxelsPerAxis
local BOX_BUFFER_BYTE_SIZE = VOXELS_PER_AXIS * VOXELS_PER_AXIS * VOXELS_PER_AXIS * HashGridConfigs.VoxelStride
local INITIAL_BOXES = math.min(HashGridConfigs.InitialBoxes or 2048, HashGridConfigs.MaxBoxes)
local MAX_BOXES = HashGridConfigs.MaxBoxes
local HASH_CAPACITY = HashGridConfigs.HashCapacity
local HASH_SLOT_STRIDE = HashGridVoxelizer.HashSlotStride
local MAX_ENTITIES = EcsConfigs.MaxEntities

-- Tables --
local HashGrid = {}
HashGrid.__index = HashGrid

export type HashGrid = typeof(setmetatable(
	{} :: {
		ClassName: string,
		EcsStorage: EcsTypes.EcsStorageTable?,
		BoxCount: number,
		HashSlots: buffer,
		BoxKeys: buffer,
		VoxelBuffer: buffer,
	},
	HashGrid
))

-- Variables --
-- weak registry so `HashGrid.Reconfigure` can re-lay out every live grid
local LiveGrids = setmetatable({}, { __mode = "k" }) :: { [any]: boolean }

-- Functions --

-- ============================================================================
-- 1. CONSTRUCTOR & LIFECYCLE
-- ============================================================================

--[=[
	Creates a new buffer-backed HashGrid spatial voxelizer instance.
	@param EcsStorage EcsTypes.EcsStorageTable? -- Default ECS storage used during Rebuild
	@return HashGrid
]=]
function HashGrid.new(EcsStorage: EcsTypes.EcsStorageTable?): HashGrid
	local self = setmetatable({
		ClassName = "HashGrid",
		EcsStorage = EcsStorage,
		BoxCount = 0,
		HashSlots = buffer.create(HASH_CAPACITY * HASH_SLOT_STRIDE),
		BoxKeys = buffer.create(0),
		VoxelBuffer = buffer.create(INITIAL_BOXES * BOX_BUFFER_BYTE_SIZE),
	}, HashGrid)

	LiveGrids[self] = true
	return self
end

--[=[
	Zeroes active chunk slots and voxel data in place without reallocating buffers.
]=]
function HashGrid:Clear()
	local ActiveBoxes = self.BoxCount
	if ActiveBoxes == 0 then
		return
	end

	buffer.fill(self.HashSlots, 0, 0, HASH_CAPACITY * HASH_SLOT_STRIDE)
	buffer.fill(self.VoxelBuffer, 0, 0, ActiveBoxes * BOX_BUFFER_BYTE_SIZE)
	self.BoxCount = 0
end

--[=[
	Clears active buffers and detaches ECS storage references.
]=]
function HashGrid:Destroy()
	self:Clear()
	self.EcsStorage = nil
end

-- ============================================================================
-- 2. REBUILD & SPATIAL VOXEL QUERIES
-- ============================================================================

--[=[
	Rebuilds the flat chunk buffers from alive ECS entities.
	Each overlapped voxel inside `self.VoxelBuffer` is populated with:
	  - bits 0..15  : ECS EntityId (first in the bitfield)
	  - bits 16..31 : VoxelData (occupied flag + local voxel coordinates)

	@param EcsStorage EcsTypes.EcsStorageTable? -- Optional override ECS storage
	@param EntityLimit number? -- Optional upper entity slot bound (defaults to EcsConfigs.MaxEntities)
	@return number -- Active chunk count after rebuild
]=]
function HashGrid:Rebuild(EcsStorage: EcsTypes.EcsStorageTable?, EntityLimit: number?): number
	local CurBufLen = buffer.len(self.VoxelBuffer)
	local MinBytes = INITIAL_BOXES * BOX_BUFFER_BYTE_SIZE
	if CurBufLen < MinBytes or CurBufLen > MAX_BOXES * BOX_BUFFER_BYTE_SIZE or CurBufLen % BOX_BUFFER_BYTE_SIZE ~= 0 then
		self.VoxelBuffer = buffer.create(MinBytes)
		buffer.fill(self.HashSlots, 0, 0, HASH_CAPACITY * HASH_SLOT_STRIDE)
		self.BoxCount = 0
	end
	self:Clear()

	local Storage = EcsStorage or self.EcsStorage
	if Storage == nil then
		return 0
	end

	local SettingsBuffer = Storage.Settings
	local PositionBuffer = Storage.Position
	local SizeBuffer = Storage.Size
	local DirectionBuffer = Storage.Direction
	local MaxSlot = EntityLimit or MAX_ENTITIES

	local HashSlots = self.HashSlots
	local BoxKeys = self.BoxKeys
	local VoxelBuffer = self.VoxelBuffer
	local CurrentBoxCount = 0

	for EntityId = 1, MaxSlot do
		if not SettingsComponent.IsAlive(EntityId, SettingsBuffer) then
			continue
		end

		CurrentBoxCount, VoxelBuffer = HashGridVoxelizer.VoxelizeEntity(
			EntityId,
			PositionBuffer,
			SizeBuffer,
			DirectionBuffer,
			HashSlots,
			BoxKeys,
			VoxelBuffer,
			CurrentBoxCount
		)
	end

	self.VoxelBuffer = VoxelBuffer
	self.BoxCount = CurrentBoxCount
	return CurrentBoxCount
end

--[=[
	Looks up the 1-based chunk index at grid coordinates (GridX, GridY, GridZ).
	@param GridX number
	@param GridY number
	@param GridZ number
	@return number -- 1-based BoxIndex, or 0 when absent
]=]
function HashGrid:GetBoxIndexAtGrid(GridX: number, GridY: number, GridZ: number): number
	return HashGridVoxelizer.FindBoxIndex(self.HashSlots, self.BoxKeys, GridX, GridY, GridZ)
end

--[=[
	Reads the raw u32 voxel bitfield at a world-space position (0 if empty or outside active chunks).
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

	local BoxIndex = HashGridVoxelizer.FindBoxIndex(self.HashSlots, self.BoxKeys, GridX, GridY, GridZ)
	if BoxIndex == 0 then
		return 0
	end

	local LocalX = GlobalX - GridX * VOXELS_PER_AXIS
	local LocalY = GlobalY - GridY * VOXELS_PER_AXIS
	local LocalZ = GlobalZ - GridZ * VOXELS_PER_AXIS
	local BoxByteBase = (BoxIndex - 1) * BOX_BUFFER_BYTE_SIZE
	local ByteOffset = BoxByteBase + HashGridVoxelizer.GetVoxelByteOffset(LocalX, LocalY, LocalZ)
	local EntityId = buffer.readu16(self.VoxelBuffer, ByteOffset)
	if EntityId == 0 then
		return 0
	end
	return HashGridVoxelizer.PackBitfield(EntityId, HashGridVoxelizer.PackVoxelData(LocalX, LocalY, LocalZ))
end

--[=[
	Re-reads `VoxelSize` / `VoxelsPerAxis` from `HashGridConfigs`, recomputes the derived layout
	values and rebuilds every live grid that has ECS storage bound. Grids without storage are
	cleared and need a `Rebuild(Storage)`.
]=]
function HashGrid.Reconfigure()
	VOXEL_SIZE = HashGridConfigs.VoxelSize
	VOXELS_PER_AXIS = HashGridConfigs.VoxelsPerAxis
	BOX_BUFFER_BYTE_SIZE = VOXELS_PER_AXIS * VOXELS_PER_AXIS * VOXELS_PER_AXIS * HashGridConfigs.VoxelStride
	INITIAL_BOXES = math.min(HashGridConfigs.InitialBoxes or 2048, HashGridConfigs.MaxBoxes)
	HashGridVoxelizer.Reconfigure()

	for Grid: any in pairs(LiveGrids) do
		Grid.VoxelBuffer = buffer.create(INITIAL_BOXES * BOX_BUFFER_BYTE_SIZE)
		buffer.fill(Grid.HashSlots, 0, 0, HASH_CAPACITY * HASH_SLOT_STRIDE)
		Grid.BoxCount = 0
		if Grid.EcsStorage ~= nil then
			Grid:Rebuild(nil, Grid.EcsStorage.EntityCount)
		end
	end
end

return HashGrid
