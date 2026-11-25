--!strict
--!native
--!optimize 2

--[=[
	@class HashGridVoxelizer
	Stateless bitfield codec and algebraic Oriented Bounding Box (OBB) voxelizer.
	Tests each world-grid voxel against an entity's Position, Size, and Rotation basis
	using the Separating Axis / local-slab inequalities and writes packed u32 bitfields
	(bits 0..15 = ECS EntityId, bits 16..31 = VoxelData).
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
local VOXELS_PER_SLICE = HashGridConfigs.VoxelsPerSlice
local VOXEL_STRIDE = HashGridConfigs.VoxelStride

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

export type BoxEntry = {
	GridX: number,
	GridY: number,
	GridZ: number,
	Min: Vector3,
	Max: Vector3,
	Bitfield: buffer,
	OccupiedCount: number,
}

export type AcquireBoxFn = (GridX: number, GridY: number, GridZ: number) -> BoxEntry

-- Tables --
local HashGridVoxelizer = {}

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
	Computes the 0-based byte offset of a local voxel (LocalX, LocalY, LocalZ) inside a Box Bitfield buffer.
	@param LocalX number
	@param LocalY number
	@param LocalZ number
	@return number -- Byte offset for buffer.readu32 / buffer.writeu32
]=]
function HashGridVoxelizer.GetVoxelByteOffset(LocalX: number, LocalY: number, LocalZ: number): number
	return (LocalX + LocalY * VOXELS_PER_AXIS + LocalZ * VOXELS_PER_SLICE) * VOXEL_STRIDE
end

-- ============================================================================
-- 2. ALGEBRAIC OBB SPACE VOXELIZATION
-- ============================================================================

--[=[
	Voxelizes a single oriented ECS entity into overlapping world-grid Box chunks.
	Evaluates the algebraic OBB-vs-voxel separating slab inequalities from the entity's
	Position, Size, and orthonormal Direction basis (Right, Up, Look), filling every
	intersected voxel's u32 bitfield with EntityId (bits 0..15) and VoxelData (bits 16..31).

	@param EntityId number
	@param PositionBuffer buffer
	@param SizeBuffer buffer
	@param DirectionBuffer buffer
	@param AcquireBox AcquireBoxFn
]=]
function HashGridVoxelizer.VoxelizeEntity(
	EntityId: number,
	PositionBuffer: buffer,
	SizeBuffer: buffer,
	DirectionBuffer: buffer,
	AcquireBox: AcquireBoxFn
)
	local ZeroBasedIndex = EntityId - 1
	local SizeOffset = ZeroBasedIndex * SIZE_STRIDE

	local SizeX = buffer.readf32(SizeBuffer, SizeOffset)
	local SizeY = buffer.readf32(SizeBuffer, SizeOffset + 4)
	local SizeZ = buffer.readf32(SizeBuffer, SizeOffset + 8)
	if SizeX <= 0 or SizeY <= 0 or SizeZ <= 0 then
		return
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

	-- World-space AABB half-reach of the rotated box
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

	-- Precompute algebraic OBB local-slab limits (half-size + projected voxel half-extent)
	local LimitRight = HalfX + HALF_VOXEL_SIZE * (AbsRx + AbsRy + AbsRz) + EPSILON
	local LimitUp = HalfY + HALF_VOXEL_SIZE * (AbsUx + AbsUy + AbsUz) + EPSILON
	local LimitLook = HalfZ + HALF_VOXEL_SIZE * (AbsLx + AbsLy + AbsLz) + EPSILON

	-- Precompute the 9 cross-axis SAT limits (WorldAxis x ObbAxis) for exact rotated-edge clipping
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

	local MaskedEntityId = bit32.band(EntityId, ECS_ID_MASK)

	for GlobalZ = MinVoxelZ, MaxVoxelZ do
		local DeltaZ = (GlobalZ + 0.5) * VOXEL_SIZE - CenterZ
		local GridZ = math.floor(GlobalZ / VOXELS_PER_AXIS)
		local LocalZ = GlobalZ - GridZ * VOXELS_PER_AXIS
		local ZSliceOffset = LocalZ * VOXELS_PER_SLICE
		local ZBits = bit32.lshift(LocalZ, LOCAL_Z_SHIFT)

		for GlobalY = MinVoxelY, MaxVoxelY do
			local DeltaY = (GlobalY + 0.5) * VOXEL_SIZE - CenterY
			if math.abs(DeltaZ * RightY - DeltaY * RightZ) > LimitExR then
				continue
			end
			if math.abs(DeltaZ * UpY - DeltaY * UpZ) > LimitExU then
				continue
			end
			if math.abs(DeltaZ * LookY - DeltaY * LookZ) > LimitExL then
				continue
			end

			local GridY = math.floor(GlobalY / VOXELS_PER_AXIS)
			local LocalY = GlobalY - GridY * VOXELS_PER_AXIS
			local YZOffset = ZSliceOffset + LocalY * VOXELS_PER_AXIS
			local YZBits = bit32.bor(VOXEL_OCCUPIED_FLAG, ZBits, bit32.lshift(LocalY, LOCAL_Y_SHIFT))

			local PartialRight = DeltaY * RightY + DeltaZ * RightZ
			local PartialUp = DeltaY * UpY + DeltaZ * UpZ
			local PartialLook = DeltaY * LookY + DeltaZ * LookZ

			local CachedGridX: number? = nil
			local CachedBox: BoxEntry? = nil

			for GlobalX = MinVoxelX, MaxVoxelX do
				local DeltaX = (GlobalX + 0.5) * VOXEL_SIZE - CenterX

				-- Algebraic local-frame slab checks: |(VoxelCenter - Center) . Axis| <= Limit
				if math.abs(DeltaX * RightX + PartialRight) > LimitRight then
					continue
				end
				if math.abs(DeltaX * UpX + PartialUp) > LimitUp then
					continue
				end
				if math.abs(DeltaX * LookX + PartialLook) > LimitLook then
					continue
				end

				-- Remaining cross-axis edge checks involving X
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

				local GridX = math.floor(GlobalX / VOXELS_PER_AXIS)
				local TargetBox = CachedBox
				if GridX ~= CachedGridX or TargetBox == nil then
					TargetBox = AcquireBox(GridX, GridY, GridZ)
					CachedGridX = GridX
					CachedBox = TargetBox
				end

				local LocalX = GlobalX - GridX * VOXELS_PER_AXIS
				local ByteOffset = (YZOffset + LocalX) * VOXEL_STRIDE
				local VoxelData = bit32.bor(YZBits, bit32.lshift(LocalX, LOCAL_X_SHIFT))
				local PackedWord = bit32.bor(MaskedEntityId, bit32.lshift(VoxelData, VOXEL_DATA_BIT_OFFSET))

				local ResolvedBox = TargetBox :: BoxEntry
				local BitfieldBuffer = ResolvedBox.Bitfield
				if buffer.readu32(BitfieldBuffer, ByteOffset) == 0 then
					ResolvedBox.OccupiedCount += 1
				end
				buffer.writeu32(BitfieldBuffer, ByteOffset, PackedWord)
			end
		end
	end
end

return HashGridVoxelizer
