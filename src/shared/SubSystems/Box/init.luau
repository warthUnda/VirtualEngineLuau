--!strict
--!native
--!optimize 2

--[=[
	@class Box
	Stateless spatial query library over the HashGrid with frozen read-only result views,
	full 15-axis OBB SAT voxel filtering, axis-aligned fast paths, and per-query
	entity deduplication through a stamp buffer (works for every entity id, no 64 cap).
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
local BOX_SIZE = HashGridConfigs.VoxelSize * HashGridConfigs.VoxelsPerAxis
local INV_BOX_SIZE = 1 / BOX_SIZE
local VOXEL_SIZE = HashGridConfigs.VoxelSize
local INV_VOXEL_SIZE = 1 / VOXEL_SIZE
local HALF_VOXEL_SIZE = VOXEL_SIZE * 0.5
local VOXELS_PER_AXIS = HashGridConfigs.VoxelsPerAxis
local VOXELS_PER_SLICE = VOXELS_PER_AXIS * VOXELS_PER_AXIS
local VOXEL_STRIDE = HashGridConfigs.VoxelStride
local BOX_BUFFER_BYTE_SIZE = VOXELS_PER_SLICE * VOXELS_PER_AXIS * VOXEL_STRIDE
local EPSILON = HashGridConfigs.Epsilon
local MAX_ENTITIES = EcsConfigs.MaxEntities

-- Variables --
local HasWarnedEntityCap = false
local QueryStamp = 0 -- goes up by one for every query, so old marks never count as "seen"

-- Tables --
local Box = {}
local BoxBackingIds: { number } = table.create(MAX_ENTITIES)
local BoundsBackingIds: { number } = table.create(MAX_ENTITIES)

-- one u32 per entity id: the stamp of the last query that saw it
local SeenStamps = buffer.create(MAX_ENTITIES * 4)

-- Local Functions --
local function CreateReadOnlyView(BackingIds: { number }): { number }
	return table.freeze(setmetatable({}, {
		__index = BackingIds,
		__len = function(): number
			return #BackingIds
		end,
		__iter = function()
			return ipairs(BackingIds)
		end,
		__newindex = function()
			error("Attempt to modify a read-only Box query result table", 2)
		end,
	})) :: any
end

local ReadOnlyBoxResults: { number } = CreateReadOnlyView(BoxBackingIds)
local ReadOnlyBoundsResults: { number } = CreateReadOnlyView(BoundsBackingIds)

local function ComputeGridBounds(
	QueryMinX: number,
	QueryMaxX: number,
	QueryMinY: number,
	QueryMaxY: number,
	QueryMinZ: number,
	QueryMaxZ: number
): (number, number, number, number, number, number)
	local MinGridX = math.floor(QueryMinX * INV_BOX_SIZE)
	local MaxGridX = math.max(MinGridX, math.floor((QueryMaxX - EPSILON) * INV_BOX_SIZE))
	local MinGridY = math.floor(QueryMinY * INV_BOX_SIZE)
	local MaxGridY = math.max(MinGridY, math.floor((QueryMaxY - EPSILON) * INV_BOX_SIZE))
	local MinGridZ = math.floor(QueryMinZ * INV_BOX_SIZE)
	local MaxGridZ = math.max(MinGridZ, math.floor((QueryMaxZ - EPSILON) * INV_BOX_SIZE))
	return MinGridX, MaxGridX, MinGridY, MaxGridY, MinGridZ, MaxGridZ
end

local function ClampLocalVoxelSpan(QueryMin: number, QueryMax: number, EntryMin: number): (number, number)
	local StartVoxel = math.max(0, math.floor((QueryMin - EntryMin) * INV_VOXEL_SIZE))
	local EndVoxel = math.min(VOXELS_PER_AXIS - 1, math.floor((QueryMax - EPSILON - EntryMin) * INV_VOXEL_SIZE))
	return StartVoxel, EndVoxel
end

--[[
	"Seen" tracking for one query.
	The callers carry two numbers through the loops (SeenLow, SeenHigh) and start both at 0.
	SeenLow is the stamp of this query. It stays 0 until the first entity is committed,
	and nothing can have been seen before that, so no stamp has to be handed out early.
	SeenHigh isn't used anymore, it is only passed along so the callers didn't have to change.
]]
local function IsEntitySeenOrInvalid(EcsId: number, SeenLow: number, SeenHigh: number): boolean
	if EcsId == 0 then
		return true
	end

	if EcsId > MAX_ENTITIES then
		if not HasWarnedEntityCap then
			HasWarnedEntityCap = true
			warn(
				"[Box] Encountered EcsId ("
					.. tostring(EcsId)
					.. ") exceeding supported entity cap ("
					.. tostring(MAX_ENTITIES)
					.. ")."
			)
		end
		return true
	end

	-- first hit of this query, nothing is seen yet
	if SeenLow == 0 then
		return false
	end

	return buffer.readu32(SeenStamps, (EcsId - 1) * 4) == SeenLow
end

local function CommitSeenEntity(
	EcsId: number,
	BackingIds: { number },
	ResultCount: number,
	SeenLow: number,
	SeenHigh: number
): (number, number, number)
	-- first hit of this query, hand out a new stamp
	if SeenLow == 0 then
		QueryStamp += 1
		SeenLow = QueryStamp
	end

	buffer.writeu32(SeenStamps, (EcsId - 1) * 4, SeenLow)
	ResultCount += 1
	BackingIds[ResultCount] = EcsId
	return ResultCount, SeenLow, SeenHigh
end

-- Functions --

-- ============================================================================
-- 1. SPATIAL BOX & RADIUS QUERIES
-- ============================================================================

--[=[
	Queries the HashGrid for all unique ECS EntityIds whose voxels collide with the given
	oriented box defined directly by its vector parts (Position, RightVector, UpVector,
	LookVector, Size) with zero CFrame allocations or Euler conversions.
	Performs coarse chunk lookup, an axis-aligned fast path or full 15-axis OBB SAT voxel
	filtering with hoisted Y-row checks, LastWord run-skipping, and stamp-buffer
	deduplication, returning a frozen read-only result view.

	@param Position Vector3 -- World-space center of the query box
	@param RightVector Vector3 -- Unit right basis vector of the query box
	@param UpVector Vector3 -- Unit up basis vector of the query box
	@param LookVector Vector3 -- Unit look basis vector of the query box
	@param Size Vector3 -- Full dimensions of the query box
	@param HashGrid HashGridModule.HashGrid -- Active spatial HashGrid instance
	@return { number } -- Frozen read-only view of colliding ECS EntityIds
]=]
function Box.GetPartsInBox(
	Position: Vector3,
	RightVector: Vector3,
	UpVector: Vector3,
	LookVector: Vector3,
	Size: Vector3,
	HashGrid: HashGridModule.HashGrid
): { number }
	table.clear(BoxBackingIds)

	if HashGrid.BoxCount == 0 then
		return ReadOnlyBoxResults
	end

	local HalfX = Size.X * 0.5
	local HalfY = Size.Y * 0.5
	local HalfZ = Size.Z * 0.5
	if HalfX <= 0 or HalfY <= 0 or HalfZ <= 0 then
		return ReadOnlyBoxResults
	end

	local CenterX, CenterY, CenterZ = Position.X, Position.Y, Position.Z
	local RightX, RightY, RightZ = RightVector.X, RightVector.Y, RightVector.Z
	local UpX, UpY, UpZ = UpVector.X, UpVector.Y, UpVector.Z
	local LookX, LookY, LookZ = LookVector.X, LookVector.Y, LookVector.Z

	if RightX * RightX + RightY * RightY + RightZ * RightZ <= EPSILON then
		RightX, RightY, RightZ = 1, 0, 0
		UpX, UpY, UpZ = 0, 1, 0
		LookX, LookY, LookZ = 0, 0, 1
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

	local MinGridX, MaxGridX, MinGridY, MaxGridY, MinGridZ, MaxGridZ =
		ComputeGridBounds(QueryMinX, QueryMaxX, QueryMinY, QueryMaxY, QueryMinZ, QueryMaxZ)

	local HashSlots = HashGrid.HashSlots
	local BoxKeys = HashGrid.BoxKeys
	local VoxelBuffer = HashGrid.VoxelBuffer

	local ResultCount = 0
	local SeenLow = 0
	local SeenHigh = 0
	local LastEcsId = 0

	local AxisLimit = 1 + EPSILON
	local IsAxisAligned = (AbsRx + AbsRy + AbsRz <= AxisLimit)
		and (AbsUx + AbsUy + AbsUz <= AxisLimit)
		and (AbsLx + AbsLy + AbsLz <= AxisLimit)

	-- Fast path: axis-aligned box scan with zero per-voxel SAT arithmetic
	if IsAxisAligned then
		for GridZ = MinGridZ, MaxGridZ do
			local StartZ, EndZ = ClampLocalVoxelSpan(QueryMinZ, QueryMaxZ, GridZ * BOX_SIZE)
			for GridY = MinGridY, MaxGridY do
				local StartY, EndY = ClampLocalVoxelSpan(QueryMinY, QueryMaxY, GridY * BOX_SIZE)
				for GridX = MinGridX, MaxGridX do
					local BoxIndex = HashGridVoxelizer.FindBoxIndex(HashSlots, BoxKeys, GridX, GridY, GridZ)
					if BoxIndex == 0 then
						continue
					end

					local BoxByteBase = (BoxIndex - 1) * BOX_BUFFER_BYTE_SIZE
					local StartX, EndX = ClampLocalVoxelSpan(QueryMinX, QueryMaxX, GridX * BOX_SIZE)

					for LocalZ = StartZ, EndZ do
						local ZByteBase = BoxByteBase + LocalZ * VOXELS_PER_SLICE * VOXEL_STRIDE
						for LocalY = StartY, EndY do
							local YZByteBase = ZByteBase + LocalY * VOXELS_PER_AXIS * VOXEL_STRIDE
							for LocalX = StartX, EndX do
								local Word = buffer.readu32(VoxelBuffer, YZByteBase + LocalX * VOXEL_STRIDE)
								if Word == 0 then
									continue
								end
								local EcsId = HashGridVoxelizer.ReadEcsId(Word)
								if EcsId == LastEcsId or IsEntitySeenOrInvalid(EcsId, SeenLow, SeenHigh) then
									continue
								end
								LastEcsId = EcsId
								ResultCount, SeenLow, SeenHigh =
									CommitSeenEntity(EcsId, BoxBackingIds, ResultCount, SeenLow, SeenHigh)
							end
						end
					end
				end
			end
		end

		return ReadOnlyBoxResults
	end

	-- Oriented path: full 15-axis SAT limits (3 OBB slabs + 9 WorldAxis x ObbAxis edge cross-axes)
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
		local EntryMinZ = GridZ * BOX_SIZE
		local StartZ, EndZ = ClampLocalVoxelSpan(QueryMinZ, QueryMaxZ, EntryMinZ)

		for GridY = MinGridY, MaxGridY do
			local EntryMinY = GridY * BOX_SIZE
			local StartY, EndY = ClampLocalVoxelSpan(QueryMinY, QueryMaxY, EntryMinY)

			for GridX = MinGridX, MaxGridX do
				local BoxIndex = HashGridVoxelizer.FindBoxIndex(HashSlots, BoxKeys, GridX, GridY, GridZ)
				if BoxIndex == 0 then
					continue
				end

				local BoxByteBase = (BoxIndex - 1) * BOX_BUFFER_BYTE_SIZE
				local EntryMinX = GridX * BOX_SIZE
				local StartX, EndX = ClampLocalVoxelSpan(QueryMinX, QueryMaxX, EntryMinX)

				for LocalZ = StartZ, EndZ do
					local DeltaZ = EntryMinZ + (LocalZ + 0.5) * VOXEL_SIZE - CenterZ
					local ZByteBase = BoxByteBase + LocalZ * VOXELS_PER_SLICE * VOXEL_STRIDE

					for LocalY = StartY, EndY do
						local DeltaY = EntryMinY + (LocalY + 0.5) * VOXEL_SIZE - CenterY
						if math.abs(DeltaZ * RightY - DeltaY * RightZ) > LimitExR then
							continue
						end
						if math.abs(DeltaZ * UpY - DeltaY * UpZ) > LimitExU then
							continue
						end
						if math.abs(DeltaZ * LookY - DeltaY * LookZ) > LimitExL then
							continue
						end

						local YZByteBase = ZByteBase + LocalY * VOXELS_PER_AXIS * VOXEL_STRIDE
						local PartialRight = DeltaY * RightY + DeltaZ * RightZ
						local PartialUp = DeltaY * UpY + DeltaZ * UpZ
						local PartialLook = DeltaY * LookY + DeltaZ * LookZ

						for LocalX = StartX, EndX do
							local Word = buffer.readu32(VoxelBuffer, YZByteBase + LocalX * VOXEL_STRIDE)
							if Word == 0 then
								continue
							end
							local EcsId = HashGridVoxelizer.ReadEcsId(Word)
							if EcsId == LastEcsId or IsEntitySeenOrInvalid(EcsId, SeenLow, SeenHigh) then
								continue
							end

							local DeltaX = EntryMinX + (LocalX + 0.5) * VOXEL_SIZE - CenterX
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

							LastEcsId = EcsId
							ResultCount, SeenLow, SeenHigh =
								CommitSeenEntity(EcsId, BoxBackingIds, ResultCount, SeenLow, SeenHigh)
						end
					end
				end
			end
		end
	end

	return ReadOnlyBoxResults
end

--[=[
	Queries the HashGrid for all unique ECS EntityIds within `Range` studs of `Position`.
	Uses shared coarse grid bounds, sphere-vs-voxel closest-point distance pruning,
	LastWord run-skipping, and stamp-buffer deduplication, returning a frozen
	read-only result view independent from `GetPartsInBox`.

	@param Position Vector3 -- World-space query center
	@param Range number -- Search radius in studs
	@param HashGrid HashGridModule.HashGrid -- Active spatial HashGrid instance
	@return { number } -- Frozen read-only view of nearby ECS EntityIds
]=]
function Box.GetPartsInBounds(
	Position: Vector3,
	Range: number,
	HashGrid: HashGridModule.HashGrid
): { number }
	table.clear(BoundsBackingIds)

	if Range <= 0 or HashGrid.BoxCount == 0 then
		return ReadOnlyBoundsResults
	end

	local RangeSq = Range * Range
	local CenterX, CenterY, CenterZ = Position.X, Position.Y, Position.Z

	local QueryMinX, QueryMaxX = CenterX - Range, CenterX + Range
	local QueryMinY, QueryMaxY = CenterY - Range, CenterY + Range
	local QueryMinZ, QueryMaxZ = CenterZ - Range, CenterZ + Range

	local MinGridX, MaxGridX, MinGridY, MaxGridY, MinGridZ, MaxGridZ =
		ComputeGridBounds(QueryMinX, QueryMaxX, QueryMinY, QueryMaxY, QueryMinZ, QueryMaxZ)

	local HashSlots = HashGrid.HashSlots
	local BoxKeys = HashGrid.BoxKeys
	local VoxelBuffer = HashGrid.VoxelBuffer

	local ResultCount = 0
	local SeenLow = 0
	local SeenHigh = 0
	local LastEcsId = 0

	for GridZ = MinGridZ, MaxGridZ do
		local EntryMinZ = GridZ * BOX_SIZE
		local StartZ, EndZ = ClampLocalVoxelSpan(QueryMinZ, QueryMaxZ, EntryMinZ)

		for GridY = MinGridY, MaxGridY do
			local EntryMinY = GridY * BOX_SIZE
			local StartY, EndY = ClampLocalVoxelSpan(QueryMinY, QueryMaxY, EntryMinY)

			for GridX = MinGridX, MaxGridX do
				local BoxIndex = HashGridVoxelizer.FindBoxIndex(HashSlots, BoxKeys, GridX, GridY, GridZ)
				if BoxIndex == 0 then
					continue
				end

				local BoxByteBase = (BoxIndex - 1) * BOX_BUFFER_BYTE_SIZE
				local EntryMinX = GridX * BOX_SIZE
				local StartX, EndX = ClampLocalVoxelSpan(QueryMinX, QueryMaxX, EntryMinX)

				for LocalZ = StartZ, EndZ do
					local Dz = math.max(0, math.abs(EntryMinZ + (LocalZ + 0.5) * VOXEL_SIZE - CenterZ) - HALF_VOXEL_SIZE)
					local DzSq = Dz * Dz
					if DzSq > RangeSq then
						continue
					end

					local ZByteBase = BoxByteBase + LocalZ * VOXELS_PER_SLICE * VOXEL_STRIDE

					for LocalY = StartY, EndY do
						local Dy =
							math.max(0, math.abs(EntryMinY + (LocalY + 0.5) * VOXEL_SIZE - CenterY) - HALF_VOXEL_SIZE)
						local DyDzSq = DzSq + Dy * Dy
						if DyDzSq > RangeSq then
							continue
						end

						local YZByteBase = ZByteBase + LocalY * VOXELS_PER_AXIS * VOXEL_STRIDE

						for LocalX = StartX, EndX do
							local Word = buffer.readu32(VoxelBuffer, YZByteBase + LocalX * VOXEL_STRIDE)
							if Word == 0 then
								continue
							end
							local EcsId = HashGridVoxelizer.ReadEcsId(Word)
							if EcsId == LastEcsId or IsEntitySeenOrInvalid(EcsId, SeenLow, SeenHigh) then
								continue
							end

							local Dx = math.max(
								0,
								math.abs(EntryMinX + (LocalX + 0.5) * VOXEL_SIZE - CenterX) - HALF_VOXEL_SIZE
							)
							if DyDzSq + Dx * Dx > RangeSq then
								continue
							end

							LastEcsId = EcsId
							ResultCount, SeenLow, SeenHigh =
								CommitSeenEntity(EcsId, BoundsBackingIds, ResultCount, SeenLow, SeenHigh)
						end
					end
				end
			end
		end
	end

	return ReadOnlyBoundsResults
end

--[=[
	Re-reads `VoxelSize` / `VoxelsPerAxis` from `HashGridConfigs` and recomputes every derived
	layout value. Call after `HashGrid.Reconfigure`.
]=]
function Box.Reconfigure()
	VOXEL_SIZE = HashGridConfigs.VoxelSize
	INV_VOXEL_SIZE = 1 / VOXEL_SIZE
	HALF_VOXEL_SIZE = VOXEL_SIZE * 0.5
	VOXELS_PER_AXIS = HashGridConfigs.VoxelsPerAxis
	VOXELS_PER_SLICE = VOXELS_PER_AXIS * VOXELS_PER_AXIS
	BOX_SIZE = VOXEL_SIZE * VOXELS_PER_AXIS
	INV_BOX_SIZE = 1 / BOX_SIZE
	BOX_BUFFER_BYTE_SIZE = VOXELS_PER_SLICE * VOXELS_PER_AXIS * VOXEL_STRIDE
end

return Box