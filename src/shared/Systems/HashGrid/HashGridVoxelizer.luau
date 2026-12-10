--!strict
--!optimize 2

--[=[
	@class HashGridVoxelizer
	Stateless bitfield codec, open-addressing buffer hash-table probe, and chunk-first
	Oriented Bounding Box (OBB) voxelizer with an axis-aligned fast path.
]=]

-- Services --
local ReplicatedStorage = game:GetService("ReplicatedStorage")

-- Libraries --
local HashGridConfigs =
	require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Configs"):WaitForChild("HashGridConfigs"))
local EcsConfigs = require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Configs"):WaitForChild("EcsConfigs"))

-- Configs --
local VOXEL_SIZE = HashGridConfigs.VoxelSize
local INV_VOXEL_SIZE = 1 / VOXEL_SIZE
local HALF_VOXEL_SIZE = VOXEL_SIZE * 0.5
local VOXELS_PER_AXIS = HashGridConfigs.VoxelsPerAxis
local VOXELS_PER_SLICE = VOXELS_PER_AXIS * VOXELS_PER_AXIS
local VOXEL_STRIDE = HashGridConfigs.VoxelStride
local BOX_BUFFER_BYTE_SIZE = VOXELS_PER_SLICE * VOXELS_PER_AXIS * VOXEL_STRIDE
local MAX_BOXES = HashGridConfigs.MaxBoxes
local HASH_CAPACITY = HashGridConfigs.HashCapacity
local HASH_MASK = HASH_CAPACITY - 1
local HASH_SLOT_STRIDE = 8 -- 4B u32 PackedKey + 4B u32 BoxIndex (8 slots per 64B cache line)

-- Packed 30-bit spatial hash constants (signed 10-bit chunk coords per axis = +-8,192 studs @ 16-stud chunks)
local COORD_BIAS = 512
local COORD_MASK = 0x3FF
local KEY_VALID_BIT = 0x40000000
local COORD_HASH_MASK = 0x1FFFF

local ECS_ID_BIT_OFFSET = HashGridConfigs.EcsIdBitOffset
local ECS_ID_BIT_COUNT = HashGridConfigs.EcsIdBitCount
local ECS_ID_MASK = bit32.lshift(1, ECS_ID_BIT_COUNT) - 1

local VOXEL_DATA_BIT_OFFSET = HashGridConfigs.VoxelDataBitOffset
local VOXEL_DATA_BIT_COUNT = HashGridConfigs.VoxelDataBitCount

local VOXEL_OCCUPIED_FLAG = 1
local LOCAL_X_SHIFT = 1
local LOCAL_Y_SHIFT = 5
local LOCAL_Z_SHIFT = 9
local LOCAL_COORD_WIDTH = 4

local POSITION_STRIDE = EcsConfigs.PositionStride
local DIRECTION_STRIDE = EcsConfigs.DirectionStride
local SIZE_STRIDE = EcsConfigs.SizeStride
local EPSILON = HashGridConfigs.Epsilon

-- Variables --
local HasWarnedMaxBoxes = false

-- Tables --
local HashGridVoxelizer = {
	HashSlotStride = HASH_SLOT_STRIDE,
}

-- Local Functions --
local function GrowVoxelBuffer(OldBuf: buffer, RequiredBoxes: number): buffer
	local CurBytes = buffer.len(OldBuf)
	local CurBoxes = math.max(1, CurBytes // BOX_BUFFER_BYTE_SIZE)
	local NewBoxes = CurBoxes * 2
	while NewBoxes < RequiredBoxes and NewBoxes < MAX_BOXES do
		NewBoxes *= 2
	end
	NewBoxes = math.min(NewBoxes, MAX_BOXES)
	local NewBuf = buffer.create(NewBoxes * BOX_BUFFER_BYTE_SIZE)
	if CurBytes > 0 then
		buffer.copy(NewBuf, 0, OldBuf, 0, math.min(CurBytes, NewBoxes * BOX_BUFFER_BYTE_SIZE))
	end
	return NewBuf
end

local function ComputeGridKey(GridX: number, GridY: number, GridZ: number): number
	return bit32.bor(
		KEY_VALID_BIT,
		bit32.band(GridX + COORD_BIAS, COORD_MASK),
		bit32.lshift(bit32.band(GridY + COORD_BIAS, COORD_MASK), 10),
		bit32.lshift(bit32.band(GridZ + COORD_BIAS, COORD_MASK), 20)
	)
end

local function HashSlotIndex(GridX: number, GridY: number, GridZ: number): number
	local MaskedX = bit32.band(GridX, COORD_HASH_MASK)
	local MaskedY = bit32.band(GridY, COORD_HASH_MASK)
	local MaskedZ = bit32.band(GridZ, COORD_HASH_MASK)
	local Mixed = bit32.bxor(MaskedX * 73856093, MaskedY * 19349663, MaskedZ * 83492791)
	return bit32.band(Mixed, HASH_MASK)
end

-- Functions --

-- ============================================================================
-- 1. BITFIELD PACKING & UNPACKING (BITS 0..15 = ECS ID, BITS 16..31 = VOXEL DATA)
-- ============================================================================

--[=[
	Packs local voxel occupancy and coordinates into the 16-bit VoxelData payload.
	@param LocalX number -- Local X voxel coordinate (0 .. VoxelsPerAxis - 1)
	@param LocalY number -- Local Y voxel coordinate (0 .. VoxelsPerAxis - 1)
	@param LocalZ number -- Local Z voxel coordinate (0 .. VoxelsPerAxis - 1)
	@return number -- 16-bit unsigned VoxelData value
]=]
function HashGridVoxelizer.PackVoxelData(LocalX: number, LocalY: number, LocalZ: number): number
	return bit32.bor(
		VOXEL_OCCUPIED_FLAG,
		bit32.lshift(LocalX, LOCAL_X_SHIFT),
		bit32.lshift(LocalY, LOCAL_Y_SHIFT),
		bit32.lshift(LocalZ, LOCAL_Z_SHIFT)
	)
end

--[=[
	Packs an ECS EntityId (bits 0..15) first, followed by VoxelData (bits 16..31), into one u32.
	@param EntityId number -- 1-based ECS entity ID (1..65535)
	@param VoxelData number -- 16-bit voxel payload
	@return number -- Packed u32 bitfield
]=]
function HashGridVoxelizer.PackBitfield(EntityId: number, VoxelData: number): number
	local MaskedId = bit32.band(EntityId, ECS_ID_MASK)
	return bit32.replace(MaskedId, VoxelData, VOXEL_DATA_BIT_OFFSET, VOXEL_DATA_BIT_COUNT)
end

--[=[
	Extracts the ECS EntityId from bits 0..15 of a u32 voxel bitfield.
	@param Bitfield number -- Packed u32 bitfield
	@return number -- ECS EntityId (0 when empty)
]=]
function HashGridVoxelizer.ReadEcsId(Bitfield: number): number
	return bit32.extract(Bitfield, ECS_ID_BIT_OFFSET, ECS_ID_BIT_COUNT)
end

--[=[
	Extracts the 16-bit VoxelData payload from bits 16..31 of a u32 voxel bitfield.
	@param Bitfield number -- Packed u32 bitfield
	@return number -- Raw 16-bit VoxelData (0 when empty)
]=]
function HashGridVoxelizer.ReadVoxelData(Bitfield: number): number
	return bit32.extract(Bitfield, VOXEL_DATA_BIT_OFFSET, VOXEL_DATA_BIT_COUNT)
end

--[=[
	Unpacks the occupied flag and local (X, Y, Z) coordinates from a u32 voxel bitfield.
	@param Bitfield number -- Packed u32 bitfield
	@return (boolean, number, number, number) -- (Occupied, LocalX, LocalY, LocalZ)
]=]
function HashGridVoxelizer.UnpackVoxelData(Bitfield: number): (boolean, number, number, number)
	local VoxelData = bit32.extract(Bitfield, VOXEL_DATA_BIT_OFFSET, VOXEL_DATA_BIT_COUNT)
	local Occupied = bit32.band(VoxelData, VOXEL_OCCUPIED_FLAG) ~= 0
	local LocalX = bit32.extract(VoxelData, LOCAL_X_SHIFT, LOCAL_COORD_WIDTH)
	local LocalY = bit32.extract(VoxelData, LOCAL_Y_SHIFT, LOCAL_COORD_WIDTH)
	local LocalZ = bit32.extract(VoxelData, LOCAL_Z_SHIFT, LOCAL_COORD_WIDTH)
	return Occupied, LocalX, LocalY, LocalZ
end

--[=[
	Computes the 0-based byte offset of a local voxel (LocalX, LocalY, LocalZ) inside a chunk slice.
	@param LocalX number
	@param LocalY number
	@param LocalZ number
	@return number -- Byte offset for buffer.readu32 / buffer.writeu32
]=]
function HashGridVoxelizer.GetVoxelByteOffset(LocalX: number, LocalY: number, LocalZ: number): number
	return (LocalX + LocalY * VOXELS_PER_AXIS + LocalZ * VOXELS_PER_SLICE) * VOXEL_STRIDE
end

-- ============================================================================
-- 2. OPEN-ADDRESSING BUFFER HASH TABLE LOOKUP & ALLOCATION
-- ============================================================================

--[=[
	Looks up a 1-based chunk index in the open-addressing HashSlots buffer (0 if absent).
	@param HashSlots buffer
	@param BoxKeys buffer
	@param GridX number
	@param GridY number
	@param GridZ number
	@return number -- 1-based BoxIndex, or 0 when not present
]=]
function HashGridVoxelizer.FindBoxIndex(
	HashSlots: buffer,
	_BoxKeys: buffer,
	GridX: number,
	GridY: number,
	GridZ: number
): number
	local TargetKey = ComputeGridKey(GridX, GridY, GridZ)
	local Slot = HashSlotIndex(GridX, GridY, GridZ)

	for _ = 1, HASH_CAPACITY do
		local SlotOffset = Slot * HASH_SLOT_STRIDE
		local SlotKey = buffer.readu32(HashSlots, SlotOffset)
		if SlotKey == 0 then
			return 0
		end
		if SlotKey == TargetKey then
			return buffer.readu32(HashSlots, SlotOffset + 4)
		end
		Slot = bit32.band(Slot + 1, HASH_MASK)
	end

	return 0
end

--[=[
	Finds or allocates a 1-based chunk index in the open-addressing 16B-slot HashSlots buffer.
	@param HashSlots buffer
	@param _BoxKeys buffer
	@param BoxCount number
	@param GridX number
	@param GridY number
	@param GridZ number
	@return (number, number) -- (BoxIndex or 0 if full, updated BoxCount)
]=]
function HashGridVoxelizer.AcquireBoxIndex(
	HashSlots: buffer,
	_BoxKeys: buffer,
	BoxCount: number,
	GridX: number,
	GridY: number,
	GridZ: number
): (number, number)
	local TargetKey = ComputeGridKey(GridX, GridY, GridZ)
	local Slot = HashSlotIndex(GridX, GridY, GridZ)

	for _ = 1, HASH_CAPACITY do
		local SlotOffset = Slot * HASH_SLOT_STRIDE
		local SlotKey = buffer.readu32(HashSlots, SlotOffset)
		if SlotKey == 0 then
			if BoxCount >= MAX_BOXES then
				if not HasWarnedMaxBoxes then
					HasWarnedMaxBoxes = true
					warn("[HashGrid] Maximum chunk capacity reached (" .. tostring(MAX_BOXES) .. "); dropping excess chunks.")
				end
				return 0, BoxCount
			end
			local NewIndex = BoxCount + 1
			buffer.writeu32(HashSlots, SlotOffset, TargetKey)
			buffer.writeu32(HashSlots, SlotOffset + 4, NewIndex)
			return NewIndex, NewIndex
		end

		if SlotKey == TargetKey then
			return buffer.readu32(HashSlots, SlotOffset + 4), BoxCount
		end

		Slot = bit32.band(Slot + 1, HASH_MASK)
	end

	return 0, BoxCount
end

-- ============================================================================
-- 3. CHUNK-FIRST ALGEBRAIC OBB & AXIS-ALIGNED VOXELIZATION
-- ============================================================================

--[=[
	Voxelizes a single ECS entity into flat HashGrid buffers using chunk-first iteration
	(at most 1 hash probe per chunk) and an axis-aligned fast path that skips all per-voxel
	SAT dot/cross checks when the entity's basis aligns with the world axes.

	@param EntityId number
	@param PositionBuffer buffer
	@param SizeBuffer buffer
	@param DirectionBuffer buffer
	@param HashSlots buffer
	@param BoxKeys buffer
	@param VoxelBuffer buffer
	@param BoxCount number
	@return number -- Updated BoxCount
]=]
function HashGridVoxelizer.VoxelizeEntity(
	EntityId: number,
	PositionBuffer: buffer,
	SizeBuffer: buffer,
	DirectionBuffer: buffer,
	HashSlots: buffer,
	BoxKeys: buffer,
	VoxelBuffer: buffer,
	BoxCount: number
): (number, buffer)
	local ZeroBasedIndex = EntityId - 1
	local SizeOffset = ZeroBasedIndex * SIZE_STRIDE

	local SizeX = buffer.readf32(SizeBuffer, SizeOffset)
	local SizeY = buffer.readf32(SizeBuffer, SizeOffset + 4)
	local SizeZ = buffer.readf32(SizeBuffer, SizeOffset + 8)
	if SizeX <= 0 or SizeY <= 0 or SizeZ <= 0 then
		return BoxCount, VoxelBuffer
	end

	local HalfX = SizeX * 0.5
	local HalfY = SizeY * 0.5
	local HalfZ = SizeZ * 0.5

	local PosOffset = ZeroBasedIndex * POSITION_STRIDE
	local CenterX = buffer.readf32(PositionBuffer, PosOffset)
	local CenterY = buffer.readf32(PositionBuffer, PosOffset + 4)
	local CenterZ = buffer.readf32(PositionBuffer, PosOffset + 8)

	local DirOffset = ZeroBasedIndex * DIRECTION_STRIDE
	local RightX = buffer.readf32(DirectionBuffer, DirOffset)
	local RightY = buffer.readf32(DirectionBuffer, DirOffset + 4)
	local RightZ = buffer.readf32(DirectionBuffer, DirOffset + 8)
	local UpX = buffer.readf32(DirectionBuffer, DirOffset + 12)
	local UpY = buffer.readf32(DirectionBuffer, DirOffset + 16)
	local UpZ = buffer.readf32(DirectionBuffer, DirOffset + 20)
	local LookX = buffer.readf32(DirectionBuffer, DirOffset + 24)
	local LookY = buffer.readf32(DirectionBuffer, DirOffset + 28)
	local LookZ = buffer.readf32(DirectionBuffer, DirOffset + 32)

	-- Fallback to identity basis when Direction component has not been initialized
	local RightMagSq = RightX * RightX + RightY * RightY + RightZ * RightZ
	if RightMagSq <= EPSILON then
		RightX, RightY, RightZ = 1, 0, 0
		UpX, UpY, UpZ = 0, 1, 0
		LookX, LookY, LookZ = 0, 0, 1
	end

	local AbsRx, AbsRy, AbsRz = math.abs(RightX), math.abs(RightY), math.abs(RightZ)
	local AbsUx, AbsUy, AbsUz = math.abs(UpX), math.abs(UpY), math.abs(UpZ)
	local AbsLx, AbsLy, AbsLz = math.abs(LookX), math.abs(LookY), math.abs(LookZ)

	-- World-space AABB half-reach of the box
	local ReachX = AbsRx * HalfX + AbsUx * HalfY + AbsLx * HalfZ
	local ReachY = AbsRy * HalfX + AbsUy * HalfY + AbsLy * HalfZ
	local ReachZ = AbsRz * HalfX + AbsUz * HalfY + AbsLz * HalfZ

	local MinVoxelX = math.floor((CenterX - ReachX) * INV_VOXEL_SIZE)
	local MaxVoxelX = math.ceil((CenterX + ReachX) * INV_VOXEL_SIZE) - 1
	local MinVoxelY = math.floor((CenterY - ReachY) * INV_VOXEL_SIZE)
	local MaxVoxelY = math.ceil((CenterY + ReachY) * INV_VOXEL_SIZE) - 1
	local MinVoxelZ = math.floor((CenterZ - ReachZ) * INV_VOXEL_SIZE)
	local MaxVoxelZ = math.ceil((CenterZ + ReachZ) * INV_VOXEL_SIZE) - 1

	if MaxVoxelX < MinVoxelX then
		MaxVoxelX = MinVoxelX
	end
	if MaxVoxelY < MinVoxelY then
		MaxVoxelY = MinVoxelY
	end
	if MaxVoxelZ < MinVoxelZ then
		MaxVoxelZ = MinVoxelZ
	end

	local MinGridX = math.floor(MinVoxelX / VOXELS_PER_AXIS)
	local MaxGridX = math.floor(MaxVoxelX / VOXELS_PER_AXIS)
	local MinGridY = math.floor(MinVoxelY / VOXELS_PER_AXIS)
	local MaxGridY = math.floor(MaxVoxelY / VOXELS_PER_AXIS)
	local MinGridZ = math.floor(MinVoxelZ / VOXELS_PER_AXIS)
	local MaxGridZ = math.floor(MaxVoxelZ / VOXELS_PER_AXIS)

	local MaskedEntityId = bit32.band(EntityId, ECS_ID_MASK)
	local CurrentBoxCount = BoxCount

	-- Unit basis is axis-aligned iff |vx| + |vy| + |vz| == 1 on all 3 axes
	local AxisLimit = 1 + EPSILON
	local IsAxisAligned = (AbsRx + AbsRy + AbsRz <= AxisLimit)
		and (AbsUx + AbsUy + AbsUz <= AxisLimit)
		and (AbsLx + AbsLy + AbsLz <= AxisLimit)

	-- Fast path: axis-aligned entities fill clamped chunk spans directly with zero SAT math
	if IsAxisAligned then
		local LastAxis = VOXELS_PER_AXIS - 1
		local PairWord = bit32.bor(MaskedEntityId, bit32.lshift(MaskedEntityId, 16))
		local AllocatedBytes = buffer.len(VoxelBuffer)
		for GridZ = MinGridZ, MaxGridZ do
			local BaseVoxelZ = GridZ * VOXELS_PER_AXIS
			local StartZ = math.max(0, MinVoxelZ - BaseVoxelZ)
			local EndZ = math.min(LastAxis, MaxVoxelZ - BaseVoxelZ)
			local FullZ = (StartZ == 0 and EndZ == LastAxis)

			for GridY = MinGridY, MaxGridY do
				local BaseVoxelY = GridY * VOXELS_PER_AXIS
				local StartY = math.max(0, MinVoxelY - BaseVoxelY)
				local EndY = math.min(LastAxis, MaxVoxelY - BaseVoxelY)
				local FullYZ = FullZ and (StartY == 0 and EndY == LastAxis)

				for GridX = MinGridX, MaxGridX do
					local BoxIndex: number
					BoxIndex, CurrentBoxCount =
						HashGridVoxelizer.AcquireBoxIndex(HashSlots, BoxKeys, CurrentBoxCount, GridX, GridY, GridZ)
					if BoxIndex == 0 then
						continue
					end

					if BoxIndex * BOX_BUFFER_BYTE_SIZE > AllocatedBytes then
						VoxelBuffer = GrowVoxelBuffer(VoxelBuffer, CurrentBoxCount)
						AllocatedBytes = buffer.len(VoxelBuffer)
					end

					local BoxByteBase = (BoxIndex - 1) * BOX_BUFFER_BYTE_SIZE
					local BaseVoxelX = GridX * VOXELS_PER_AXIS
					local StartX = math.max(0, MinVoxelX - BaseVoxelX)
					local EndX = math.min(LastAxis, MaxVoxelX - BaseVoxelX)

					if FullYZ and StartX == 0 and EndX == LastAxis and BOX_BUFFER_BYTE_SIZE % 16 == 0 then
						for Off = 0, BOX_BUFFER_BYTE_SIZE - 16, 16 do
							buffer.writeu32(VoxelBuffer, BoxByteBase + Off, PairWord)
							buffer.writeu32(VoxelBuffer, BoxByteBase + Off + 4, PairWord)
							buffer.writeu32(VoxelBuffer, BoxByteBase + Off + 8, PairWord)
							buffer.writeu32(VoxelBuffer, BoxByteBase + Off + 12, PairWord)
						end
						continue
					end

					for LocalZ = StartZ, EndZ do
						local ZSliceOffset = LocalZ * VOXELS_PER_SLICE
						for LocalY = StartY, EndY do
							local YZDstBase = BoxByteBase + (ZSliceOffset + LocalY * VOXELS_PER_AXIS) * VOXEL_STRIDE
							for LocalX = StartX, EndX do
								buffer.writeu16(VoxelBuffer, YZDstBase + LocalX * VOXEL_STRIDE, MaskedEntityId)
							end
						end
					end
				end
			end
		end

		return CurrentBoxCount, VoxelBuffer
	end

	-- Oriented path: precompute 3 OBB local-slab limits + 9 cross-axis SAT limits
	local LimitRight = HalfX + HALF_VOXEL_SIZE * (AbsRx + AbsRy + AbsRz) + EPSILON
	local LimitUp = HalfY + HALF_VOXEL_SIZE * (AbsUx + AbsUy + AbsUz) + EPSILON
	local LimitLook = HalfZ + HALF_VOXEL_SIZE * (AbsLx + AbsLy + AbsLz) + EPSILON

	local LimitExR = HalfY * math.abs(UpZ * RightY - UpY * RightZ)
		+ HalfZ * math.abs(LookZ * RightY - LookY * RightZ)
		+ HALF_VOXEL_SIZE * (AbsRy + AbsRz)
		+ EPSILON
	local LimitEyR = HalfY * math.abs(UpX * RightZ - UpZ * RightX)
		+ HalfZ * math.abs(LookX * RightZ - LookZ * RightX)
		+ HALF_VOXEL_SIZE * (AbsRx + AbsRz)
		+ EPSILON
	local LimitEzR = HalfY * math.abs(UpY * RightX - UpX * RightY)
		+ HalfZ * math.abs(LookY * RightX - LookX * RightY)
		+ HALF_VOXEL_SIZE * (AbsRx + AbsRy)
		+ EPSILON

	local LimitExU = HalfX * math.abs(RightZ * UpY - RightY * UpZ)
		+ HalfZ * math.abs(LookZ * UpY - LookY * UpZ)
		+ HALF_VOXEL_SIZE * (AbsUy + AbsUz)
		+ EPSILON
	local LimitEyU = HalfX * math.abs(RightX * UpZ - RightZ * UpX)
		+ HalfZ * math.abs(LookX * UpZ - LookZ * UpX)
		+ HALF_VOXEL_SIZE * (AbsUx + AbsUz)
		+ EPSILON
	local LimitEzU = HalfX * math.abs(RightY * UpX - RightX * UpY)
		+ HalfZ * math.abs(LookY * UpX - LookX * UpY)
		+ HALF_VOXEL_SIZE * (AbsUx + AbsUy)
		+ EPSILON

	local LimitExL = HalfX * math.abs(RightZ * LookY - RightY * LookZ)
		+ HalfY * math.abs(UpZ * LookY - UpY * LookZ)
		+ HALF_VOXEL_SIZE * (AbsLy + AbsLz)
		+ EPSILON
	local LimitEyL = HalfX * math.abs(RightX * LookZ - RightZ * LookX)
		+ HalfY * math.abs(UpX * LookZ - UpZ * LookX)
		+ HALF_VOXEL_SIZE * (AbsLx + AbsLz)
		+ EPSILON
	local LimitEzL = HalfX * math.abs(RightY * LookX - RightX * LookY)
		+ HalfY * math.abs(UpY * LookX - UpX * LookY)
		+ HALF_VOXEL_SIZE * (AbsLx + AbsLy)
		+ EPSILON

	for GridZ = MinGridZ, MaxGridZ do
		local BaseVoxelZ = GridZ * VOXELS_PER_AXIS
		local StartZ = math.max(0, MinVoxelZ - BaseVoxelZ)
		local EndZ = math.min(VOXELS_PER_AXIS - 1, MaxVoxelZ - BaseVoxelZ)

		for GridY = MinGridY, MaxGridY do
			local BaseVoxelY = GridY * VOXELS_PER_AXIS
			local StartY = math.max(0, MinVoxelY - BaseVoxelY)
			local EndY = math.min(VOXELS_PER_AXIS - 1, MaxVoxelY - BaseVoxelY)

			for GridX = MinGridX, MaxGridX do
				local BaseVoxelX = GridX * VOXELS_PER_AXIS
				local StartX = math.max(0, MinVoxelX - BaseVoxelX)
				local EndX = math.min(VOXELS_PER_AXIS - 1, MaxVoxelX - BaseVoxelX)

				local BoxByteBase = -1
				if CurrentBoxCount >= MAX_BOXES then
					local ExistingIdx = HashGridVoxelizer.FindBoxIndex(HashSlots, BoxKeys, GridX, GridY, GridZ)
					if ExistingIdx == 0 then
						continue
					end
					BoxByteBase = (ExistingIdx - 1) * BOX_BUFFER_BYTE_SIZE
				end
				local ChunkFull = false

				for LocalZ = StartZ, EndZ do
					if ChunkFull then
						break
					end

					local DeltaZ = (BaseVoxelZ + LocalZ + 0.5) * VOXEL_SIZE - CenterZ
					local ZSliceOffset = LocalZ * VOXELS_PER_SLICE

					for LocalY = StartY, EndY do
						if ChunkFull then
							break
						end

						local DeltaY = (BaseVoxelY + LocalY + 0.5) * VOXEL_SIZE - CenterY
						if math.abs(DeltaZ * RightY - DeltaY * RightZ) > LimitExR then
							continue
						end
						if math.abs(DeltaZ * UpY - DeltaY * UpZ) > LimitExU then
							continue
						end
						if math.abs(DeltaZ * LookY - DeltaY * LookZ) > LimitExL then
							continue
						end

						local YZOffset = ZSliceOffset + LocalY * VOXELS_PER_AXIS
						local PartialRight = DeltaY * RightY + DeltaZ * RightZ
						local PartialUp = DeltaY * UpY + DeltaZ * UpZ
						local PartialLook = DeltaY * LookY + DeltaZ * LookZ

						for LocalX = StartX, EndX do
							local DeltaX = (BaseVoxelX + LocalX + 0.5) * VOXEL_SIZE - CenterX

							if math.abs(DeltaX * RightX + PartialRight) > LimitRight then
								continue
							end
							if math.abs(DeltaX * UpX + PartialUp) > LimitUp then
								continue
							end
							if math.abs(DeltaX * LookX + PartialLook) > LimitLook then
								continue
							end
							if math.abs(DeltaX * RightZ - DeltaZ * RightX) > LimitEyR then
								continue
							end
							if math.abs(DeltaY * RightX - DeltaX * RightY) > LimitEzR then
								continue
							end
							if math.abs(DeltaX * UpZ - DeltaZ * UpX) > LimitEyU then
								continue
							end
							if math.abs(DeltaY * UpX - DeltaX * UpY) > LimitEzU then
								continue
							end
							if math.abs(DeltaX * LookZ - DeltaZ * LookX) > LimitEyL then
								continue
							end
							if math.abs(DeltaY * LookX - DeltaX * LookY) > LimitEzL then
								continue
							end

							if BoxByteBase < 0 then
								local BoxIndex: number
								BoxIndex, CurrentBoxCount = HashGridVoxelizer.AcquireBoxIndex(
									HashSlots,
									BoxKeys,
									CurrentBoxCount,
									GridX,
									GridY,
									GridZ
								)
								if BoxIndex == 0 then
									ChunkFull = true
									break
								end
								if BoxIndex * BOX_BUFFER_BYTE_SIZE > buffer.len(VoxelBuffer) then
									VoxelBuffer = GrowVoxelBuffer(VoxelBuffer, CurrentBoxCount)
								end
								BoxByteBase = (BoxIndex - 1) * BOX_BUFFER_BYTE_SIZE
							end

							buffer.writeu16(
								VoxelBuffer,
								BoxByteBase + (YZOffset + LocalX) * VOXEL_STRIDE,
								MaskedEntityId
							)
						end
					end
				end
			end
		end
	end

	return CurrentBoxCount, VoxelBuffer
end

--[=[
	Re-reads `VoxelSize` / `VoxelsPerAxis` from `HashGridConfigs` and recomputes every derived
	layout value. Called by `HashGrid.Reconfigure`.
]=]
function HashGridVoxelizer.Reconfigure()
	VOXEL_SIZE = HashGridConfigs.VoxelSize
	INV_VOXEL_SIZE = 1 / VOXEL_SIZE
	HALF_VOXEL_SIZE = VOXEL_SIZE * 0.5
	VOXELS_PER_AXIS = HashGridConfigs.VoxelsPerAxis
	VOXELS_PER_SLICE = VOXELS_PER_AXIS * VOXELS_PER_AXIS
	VOXEL_STRIDE = HashGridConfigs.VoxelStride
	BOX_BUFFER_BYTE_SIZE = VOXELS_PER_SLICE * VOXELS_PER_AXIS * VOXEL_STRIDE
end

return HashGridVoxelizer
