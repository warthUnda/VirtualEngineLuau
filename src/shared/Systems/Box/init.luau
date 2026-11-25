--!strict
--!native
--!optimize 2

--[=[
	@class Box
	Stateless spatial box query library over the HashGrid.
]=]

-- Services --
local ReplicatedStorage = game:GetService("ReplicatedStorage")

-- Libraries --
local SharedFolder = ReplicatedStorage:WaitForChild("Shared")
local ConfigsFolder = SharedFolder:WaitForChild("Configs")
local SystemsFolder = SharedFolder:WaitForChild("Systems")

local EcsConfigs = require(ConfigsFolder:WaitForChild("EcsConfigs"))
local HashGridConfigs = require(ConfigsFolder:WaitForChild("HashGridConfigs"))
local HashGridFolder = SystemsFolder:WaitForChild("HashGrid")
local HashGridModule = require(HashGridFolder)
local HashGridVoxelizer = require(HashGridFolder:WaitForChild("HashGridVoxelizer"))

-- Configs --
local BOX_SIZE = HashGridConfigs.BoxSize
local INV_BOX_SIZE = 1 / BOX_SIZE
local VOXEL_SIZE = HashGridConfigs.VoxelSize
local INV_VOXEL_SIZE = 1 / VOXEL_SIZE
local HALF_VOXEL_SIZE = VOXEL_SIZE * 0.5
local VOXELS_PER_AXIS = HashGridConfigs.VoxelsPerAxis
local EPSILON = HashGridConfigs.Epsilon
local MAX_ENTITIES = EcsConfigs.MaxEntities

-- Variables --
local QueryStamp = 0

-- Buffers
local SeenStamps = buffer.create((MAX_ENTITIES + 1) * 4)

-- Tables --
local Box = {}
local ResultEntityIds: { number } = table.create(MAX_ENTITIES)

-- Local Functions --
local function BeginQuery(): number
	table.clear(ResultEntityIds)
	QueryStamp += 1
	if QueryStamp >= 0xFFFFFFFF then
		buffer.fill(SeenStamps, 0, 0, (MAX_ENTITIES + 1) * 4)
		QueryStamp = 1
	end
	return QueryStamp
end

-- Functions --

-- ============================================================================
-- 1. SPATIAL BOX QUERIES
-- ============================================================================

--[=[
	Queries the HashGrid for all unique ECS EntityIds whose voxels collide with the given
	oriented box (Position, Orientation in degrees, Size).
	First performs a coarse chunk lookup using HashGridConfigs.BoxSize, then tests candidate
	voxels algebraically against the OBB local-slab inequalities and returns a pre-allocated,
	deduplicated array of EntityIds.

	@param Position Vector3 -- World-space center of the query box
	@param Orientation Vector3 -- Euler orientation in degrees (X, Y, Z)
	@param Size Vector3 -- Full dimensions of the query box
	@param HashGrid HashGridModule.HashGrid -- Active spatial HashGrid instance
	@return { number } -- Pre-allocated array of colliding ECS EntityIds (reused across calls)
]=]
function Box.GetPartsInBox(
	Position: Vector3,
	Orientation: Vector3,
	Size: Vector3,
	HashGrid: HashGridModule.HashGrid
): { number }
	local HalfX = Size.X * 0.5
	local HalfY = Size.Y * 0.5
	local HalfZ = Size.Z * 0.5
	if HalfX <= 0 or HalfY <= 0 or HalfZ <= 0 then
		table.clear(ResultEntityIds)
		return ResultEntityIds
	end

	local Stamp = BeginQuery()

	local CenterX = Position.X
	local CenterY = Position.Y
	local CenterZ = Position.Z

	local RightX, RightY, RightZ = 1, 0, 0
	local UpX, UpY, UpZ = 0, 1, 0
	local LookX, LookY, LookZ = 0, 0, 1

	local IsOriented = Orientation.X ~= 0 or Orientation.Y ~= 0 or Orientation.Z ~= 0
	if IsOriented then
		local Basis = CFrame.fromOrientation(
			math.rad(Orientation.X),
			math.rad(Orientation.Y),
			math.rad(Orientation.Z)
		)
		local R = Basis.RightVector
		local U = Basis.UpVector
		local L = Basis.LookVector
		RightX, RightY, RightZ = R.X, R.Y, R.Z
		UpX, UpY, UpZ = U.X, U.Y, U.Z
		LookX, LookY, LookZ = L.X, L.Y, L.Z
	end

	local AbsRx, AbsRy, AbsRz = math.abs(RightX), math.abs(RightY), math.abs(RightZ)
	local AbsUx, AbsUy, AbsUz = math.abs(UpX), math.abs(UpY), math.abs(UpZ)
	local AbsLx, AbsLy, AbsLz = math.abs(LookX), math.abs(LookY), math.abs(LookZ)

	local ReachX = AbsRx * HalfX + AbsUx * HalfY + AbsLx * HalfZ
	local ReachY = AbsRy * HalfX + AbsUy * HalfY + AbsLy * HalfZ
	local ReachZ = AbsRz * HalfX + AbsUz * HalfY + AbsLz * HalfZ

	local QueryMinX, QueryMaxX = CenterX - ReachX, CenterX + ReachX
	local QueryMinY, QueryMaxY = CenterY - ReachY, CenterY + ReachY
	local QueryMinZ, QueryMaxZ = CenterZ - ReachZ, CenterZ + ReachZ

	local LimitRight = HalfX + HALF_VOXEL_SIZE * (AbsRx + AbsRy + AbsRz) + EPSILON
	local LimitUp = HalfY + HALF_VOXEL_SIZE * (AbsUx + AbsUy + AbsUz) + EPSILON
	local LimitLook = HalfZ + HALF_VOXEL_SIZE * (AbsLx + AbsLy + AbsLz) + EPSILON

	-- 1. Coarse chunk lookup using HashGridConfigs.BoxSize
	local MinGridX = math.floor(QueryMinX * INV_BOX_SIZE)
	local MaxGridX = math.floor((QueryMaxX - EPSILON) * INV_BOX_SIZE)
	local MinGridY = math.floor(QueryMinY * INV_BOX_SIZE)
	local MaxGridY = math.floor((QueryMaxY - EPSILON) * INV_BOX_SIZE)
	local MinGridZ = math.floor(QueryMinZ * INV_BOX_SIZE)
	local MaxGridZ = math.floor((QueryMaxZ - EPSILON) * INV_BOX_SIZE)

	if MaxGridX < MinGridX then
		MaxGridX = MinGridX
	end
	if MaxGridY < MinGridY then
		MaxGridY = MinGridY
	end
	if MaxGridZ < MinGridZ then
		MaxGridZ = MinGridZ
	end

	local ResultCount = 0

	for GridZ = MinGridZ, MaxGridZ do
		for GridY = MinGridY, MaxGridY do
			for GridX = MinGridX, MaxGridX do
				local Entry = HashGrid:GetBoxAtGrid(GridX, GridY, GridZ)
				if Entry == nil or Entry.OccupiedCount == 0 then
					continue
				end

				local EntryMin = Entry.Min
				local StartX = math.max(0, math.floor((QueryMinX - EntryMin.X) * INV_VOXEL_SIZE))
				local EndX = math.min(VOXELS_PER_AXIS - 1, math.floor((QueryMaxX - EPSILON - EntryMin.X) * INV_VOXEL_SIZE))
				local StartY = math.max(0, math.floor((QueryMinY - EntryMin.Y) * INV_VOXEL_SIZE))
				local EndY = math.min(VOXELS_PER_AXIS - 1, math.floor((QueryMaxY - EPSILON - EntryMin.Y) * INV_VOXEL_SIZE))
				local StartZ = math.max(0, math.floor((QueryMinZ - EntryMin.Z) * INV_VOXEL_SIZE))
				local EndZ = math.min(VOXELS_PER_AXIS - 1, math.floor((QueryMaxZ - EPSILON - EntryMin.Z) * INV_VOXEL_SIZE))

				local BitfieldBuffer = Entry.Bitfield

				-- 2. Algebraic voxel-vs-box check inside candidate chunk
				for LocalZ = StartZ, EndZ do
					local DeltaZ = EntryMin.Z + (LocalZ + 0.5) * VOXEL_SIZE - CenterZ
					for LocalY = StartY, EndY do
						local DeltaY = EntryMin.Y + (LocalY + 0.5) * VOXEL_SIZE - CenterY
						local PartialRight = DeltaY * RightY + DeltaZ * RightZ
						local PartialUp = DeltaY * UpY + DeltaZ * UpZ
						local PartialLook = DeltaY * LookY + DeltaZ * LookZ

						for LocalX = StartX, EndX do
							if IsOriented then
								local DeltaX = EntryMin.X + (LocalX + 0.5) * VOXEL_SIZE - CenterX
								if math.abs(DeltaX * RightX + PartialRight) > LimitRight then
									continue
								end
								if math.abs(DeltaX * UpX + PartialUp) > LimitUp then
									continue
								end
								if math.abs(DeltaX * LookX + PartialLook) > LimitLook then
									continue
								end
							end

							local ByteOffset = HashGridVoxelizer.GetVoxelByteOffset(LocalX, LocalY, LocalZ)
							local Word = buffer.readu32(BitfieldBuffer, ByteOffset)
							if Word == 0 then
								continue
							end

							local EcsId = HashGridVoxelizer.ReadEcsId(Word)
							if EcsId == 0 or EcsId > MAX_ENTITIES then
								continue
							end

							local StampOffset = EcsId * 4
							if buffer.readu32(SeenStamps, StampOffset) == Stamp then
								continue
							end

							buffer.writeu32(SeenStamps, StampOffset, Stamp)
							ResultCount += 1
							ResultEntityIds[ResultCount] = EcsId
						end
					end
				end
			end
		end
	end

	return ResultEntityIds
end

--[=[
	Queries the HashGrid for all unique ECS EntityIds within `Range` studs of `Position`.
	First performs a coarse chunk lookup using HashGridConfigs.BoxSize, then checks each
	candidate voxel algebraically via sphere-vs-voxel closest-point distance and returns
	the pre-allocated, deduplicated array of EntityIds.

	@param Position Vector3 -- World-space query center
	@param Range number -- Search radius in studs
	@param HashGrid HashGridModule.HashGrid -- Active spatial HashGrid instance
	@return { number } -- Pre-allocated array of nearby ECS EntityIds (reused across calls)
]=]
function Box.GetPartsInBounds(
	Position: Vector3,
	Range: number,
	HashGrid: HashGridModule.HashGrid
): { number }
	if Range <= 0 then
		table.clear(ResultEntityIds)
		return ResultEntityIds
	end

	local Stamp = BeginQuery()
	local RangeSq = Range * Range

	local CenterX = Position.X
	local CenterY = Position.Y
	local CenterZ = Position.Z

	local QueryMinX, QueryMaxX = CenterX - Range, CenterX + Range
	local QueryMinY, QueryMaxY = CenterY - Range, CenterY + Range
	local QueryMinZ, QueryMaxZ = CenterZ - Range, CenterZ + Range

	-- 1. Coarse chunk lookup using HashGridConfigs.BoxSize
	local MinGridX = math.floor(QueryMinX * INV_BOX_SIZE)
	local MaxGridX = math.floor((QueryMaxX - EPSILON) * INV_BOX_SIZE)
	local MinGridY = math.floor(QueryMinY * INV_BOX_SIZE)
	local MaxGridY = math.floor((QueryMaxY - EPSILON) * INV_BOX_SIZE)
	local MinGridZ = math.floor(QueryMinZ * INV_BOX_SIZE)
	local MaxGridZ = math.floor((QueryMaxZ - EPSILON) * INV_BOX_SIZE)

	if MaxGridX < MinGridX then
		MaxGridX = MinGridX
	end
	if MaxGridY < MinGridY then
		MaxGridY = MinGridY
	end
	if MaxGridZ < MinGridZ then
		MaxGridZ = MinGridZ
	end

	local ResultCount = 0

	for GridZ = MinGridZ, MaxGridZ do
		for GridY = MinGridY, MaxGridY do
			for GridX = MinGridX, MaxGridX do
				local Entry = HashGrid:GetBoxAtGrid(GridX, GridY, GridZ)
				if Entry == nil or Entry.OccupiedCount == 0 then
					continue
				end

				local EntryMin = Entry.Min
				local StartX = math.max(0, math.floor((QueryMinX - EntryMin.X) * INV_VOXEL_SIZE))
				local EndX = math.min(VOXELS_PER_AXIS - 1, math.floor((QueryMaxX - EPSILON - EntryMin.X) * INV_VOXEL_SIZE))
				local StartY = math.max(0, math.floor((QueryMinY - EntryMin.Y) * INV_VOXEL_SIZE))
				local EndY = math.min(VOXELS_PER_AXIS - 1, math.floor((QueryMaxY - EPSILON - EntryMin.Y) * INV_VOXEL_SIZE))
				local StartZ = math.max(0, math.floor((QueryMinZ - EntryMin.Z) * INV_VOXEL_SIZE))
				local EndZ = math.min(VOXELS_PER_AXIS - 1, math.floor((QueryMaxZ - EPSILON - EntryMin.Z) * INV_VOXEL_SIZE))

				local BitfieldBuffer = Entry.Bitfield

				-- 2. Algebraic sphere-vs-voxel closest-point check inside candidate chunk
				for LocalZ = StartZ, EndZ do
					local Dz = math.max(0, math.abs(EntryMin.Z + (LocalZ + 0.5) * VOXEL_SIZE - CenterZ) - HALF_VOXEL_SIZE)
					local DzSq = Dz * Dz
					if DzSq > RangeSq then
						continue
					end

					for LocalY = StartY, EndY do
						local Dy = math.max(0, math.abs(EntryMin.Y + (LocalY + 0.5) * VOXEL_SIZE - CenterY) - HALF_VOXEL_SIZE)
						local DyDzSq = DzSq + Dy * Dy
						if DyDzSq > RangeSq then
							continue
						end

						for LocalX = StartX, EndX do
							local Dx = math.max(0, math.abs(EntryMin.X + (LocalX + 0.5) * VOXEL_SIZE - CenterX) - HALF_VOXEL_SIZE)
							if DyDzSq + Dx * Dx > RangeSq then
								continue
							end

							local ByteOffset = HashGridVoxelizer.GetVoxelByteOffset(LocalX, LocalY, LocalZ)
							local Word = buffer.readu32(BitfieldBuffer, ByteOffset)
							if Word == 0 then
								continue
							end

							local EcsId = HashGridVoxelizer.ReadEcsId(Word)
							if EcsId == 0 or EcsId > MAX_ENTITIES then
								continue
							end

							local StampOffset = EcsId * 4
							if buffer.readu32(SeenStamps, StampOffset) == Stamp then
								continue
							end

							buffer.writeu32(SeenStamps, StampOffset, Stamp)
							ResultCount += 1
							ResultEntityIds[ResultCount] = EcsId
						end
					end
				end
			end
		end
	end

	return ResultEntityIds
end

return Box
