--!strict
--!native
--!optimize 2

--[=[
	@class HashGridConfigs
	Configuration constants for world-space spatial HashGrid chunks and u32 voxel bitfields.
]=]

-- Tables --
local HashGridConfigs = {}

-- Spatial Grid Settings --
HashGridConfigs.VoxelSize = 4 :: number
HashGridConfigs.VoxelsPerAxis = 4 :: number -- 1..16 (4 bits per local axis inside VoxelData)
HashGridConfigs.BoxSize = (HashGridConfigs.VoxelSize * HashGridConfigs.VoxelsPerAxis) :: number
HashGridConfigs.VoxelsPerSlice = (HashGridConfigs.VoxelsPerAxis * HashGridConfigs.VoxelsPerAxis) :: number
HashGridConfigs.VoxelsPerBox = (HashGridConfigs.VoxelsPerSlice * HashGridConfigs.VoxelsPerAxis) :: number
HashGridConfigs.VoxelStride = 4 :: number -- 1 u32 (4 bytes) per voxel slot
HashGridConfigs.BoxBufferByteSize = (HashGridConfigs.VoxelsPerBox * HashGridConfigs.VoxelStride) :: number
HashGridConfigs.MaxBoxes = 512 :: number -- max active chunks in flat buffer storage
HashGridConfigs.HashCapacity = 1024 :: number -- power-of-2 open-addressing slot count (>= 2x MaxBoxes)

-- Bitfield Layout (one u32 per voxel) --
-- bits 0..15  : ECS EntityId (0 = empty, 1..65535 = occupying entity)
-- bits 16..31 : VoxelData (bit 0 = occupied, bits 1..4 = LocalX, bits 5..8 = LocalY, bits 9..12 = LocalZ)
HashGridConfigs.EcsIdBitOffset = 0 :: number
HashGridConfigs.EcsIdBitCount = 16 :: number
HashGridConfigs.VoxelDataBitOffset = 16 :: number
HashGridConfigs.VoxelDataBitCount = 16 :: number

HashGridConfigs.Epsilon = 1e-5 :: number

return HashGridConfigs
