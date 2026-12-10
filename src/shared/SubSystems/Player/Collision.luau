--!strict
--[[
	Player collision: cheap broad phase first, then raycasts against the exact triangles.

	Broad phase : Box.GetPartsInBounds asks the HashGrid if anything is near the player at all.
	              nothing near = no rays, we just fall.
	Narrow phase: BVH rays
	  down   -> ground  (5 rays under the feet, highest floor wins)
	  up     -> ceiling (5 rays over the head, lowest ceiling wins)
	  around -> walls   (ring of directions x 4 heights, only the ones we walk toward)

	Position is the CENTER of the player. Feet are FEET_OFFSET below it.

	The up and down rays are swept: they cover the whole distance we moved this frame,
	so falling fast can't skip right past a thin floor.
]]

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local SharedFolder = ReplicatedStorage:WaitForChild("Shared")
local SystemsFolder = SharedFolder:WaitForChild("Systems")
local SubSystemsFolder = SharedFolder:WaitForChild("SubSystems")
local ConfigsFolder = SharedFolder:WaitForChild("Configs")
local SharedGameplay = ReplicatedStorage:WaitForChild("SharedGameplay")

local Bvh = require(SystemsFolder:WaitForChild("Bvh"))
local HashGrid = require(SystemsFolder:WaitForChild("HashGrid"))
local HashGridConfigs = require(ConfigsFolder:WaitForChild("HashGridConfigs"))
local Box = require(SubSystemsFolder:WaitForChild("Box"))
local PlayerPhysicsConfig = require(SharedGameplay:WaitForChild("Configs"):WaitForChild("PlayerPhysics"))

-- player shape
local FEET_OFFSET = 3 -- center to feet
local HEAD_OFFSET = 2 -- center to top of head
local RADIUS = PlayerPhysicsConfig.PlayerCollisionRadius :: number
local SKIN_WIDTH = PlayerPhysicsConfig.SlideSkinWidth :: number -- kept between the player radius and walls when pushing out

-- ground
local STEP_HEIGHT = 1.5 -- tallest ledge we just walk up
local SNAP_DISTANCE = 0.5 -- how far below the feet still counts as standing
local MIN_FLOOR_NORMAL_Y = 0.7 -- flatter than this = floor, steeper = wall

-- falling
local GRAVITY = 196.2 -- set to 0 to turn gravity off
local MAX_FALL_SPEED = 200

-- walls
local WALL_DIRECTIONS = 12 -- rays in the ring. fewer = thin poles can slip between rays
local WALL_HEIGHT_LEVELS = 4 -- rings stacked from the step height up to the head
local WALL_RAY_MIN_DOT = 0.1 -- only cast rays that point at least a bit where we're walking
local MAX_WALL_NORMAL_Y = 0.7 -- hits flatter than this are floor/ceiling, not wall

-- broad phase, has to be bigger than the longest ray (we add the distance fallen on top of it)
local NEAR_RANGE = 6

-- how long we can fall before we complain that nothing ever showed up under us
local VOID_WARN_SECONDS = 4

local MAX_GRID_BOXES = HashGridConfigs.MaxBoxes

local UP = Vector3.new(0, 1, 0)
local DOWN = Vector3.new(0, -1, 0)

-- a ray every 360/WALL_DIRECTIONS degrees can miss a wall that sits between two rays,
-- so we make the rays a little longer than the radius to cover that gap
local WALL_RAY_LENGTH = (RADIUS + SKIN_WIDTH) / math.cos(math.pi / WALL_DIRECTIONS)

-- wall rays start just above step height, otherwise a small ledge would block us instead of being stepped on
local LOW_RAY_HEIGHT = -FEET_OFFSET + STEP_HEIGHT + 0.1
local HIGH_RAY_HEIGHT = HEAD_OFFSET - 0.2

local WallHeights: { number } = {}
for Level = 0, WALL_HEIGHT_LEVELS - 1 do
	local Alpha = Level / (WALL_HEIGHT_LEVELS - 1)
	table.insert(WallHeights, LOW_RAY_HEIGHT + (HIGH_RAY_HEIGHT - LOW_RAY_HEIGHT) * Alpha)
end

-- directions around the player, built once
local WallDirs: { Vector3 } = {}
for Index = 0, WALL_DIRECTIONS - 1 do
	local Angle = Index * 2 * math.pi / WALL_DIRECTIONS
	table.insert(WallDirs, Vector3.new(math.cos(Angle), 0, math.sin(Angle)))
end

-- center + 4 corners, used for the up and down rays
local Corner = RADIUS * 0.7071
local Spots: { Vector3 } = {
	Vector3.zero,
	Vector3.new(Corner, 0, Corner),
	Vector3.new(Corner, 0, -Corner),
	Vector3.new(-Corner, 0, Corner),
	Vector3.new(-Corner, 0, -Corner),
}

-- debug state for the "falling forever" warning
local FallTime = 0
local HasWarnedAboutVoid = false

local Collision = {}

-- one ray. gives back the distance and the normal turned to face the ray start
-- (we can't be sure how the triangles are wound, so we flip instead of trusting it)
local function Cast(Root: Bvh.Node, Origin: Vector3, Direction: Vector3, MaxDistance: number): (number?, Vector3?)
	local Hit, Distance = Bvh.raycast(Root, Origin, Direction, MaxDistance)
	if not Hit or not Distance then
		return nil, nil
	end

	local Normal = Hit.normal
	if Normal:Dot(Direction) > 0 then
		Normal = -Normal
	end
	return Distance, Normal
end

local function SomethingIsNear(Position: Vector3, Reach: number, Grid: HashGrid.HashGrid?): boolean
	if not Grid then
		return true -- no grid, can't skip anything
	end

	-- a full grid threw chunks away, so "nothing here" can't be trusted
	if Grid.BoxCount >= MAX_GRID_BOXES then
		return true
	end

	return #Box.GetPartsInBounds(Position, Reach, Grid) > 0
end

-- push the player back out of any wall we're walking into
local function PushOutOfWalls(Root: Bvh.Node, Position: Vector3, MoveDir: Vector3): Vector3
	for _, Dir in WallDirs do
		if Dir:Dot(MoveDir) < WALL_RAY_MIN_DOT then
			continue
		end

		for _, Height in WallHeights do
			local Origin = Position + Vector3.new(0, Height, 0)
			local Distance, Normal = Cast(Root, Origin, Dir, WALL_RAY_LENGTH)
			if not Distance or not Normal then
				continue
			end

			-- floors and ceilings get handled by the up/down rays
			if math.abs(Normal.Y) > MAX_WALL_NORMAL_Y then
				continue
			end

			-- how far the wall really is from us, measured straight along its normal
			-- (a ray hitting at an angle travels further than the wall is away)
			local Flat = Vector3.new(Normal.X, 0, Normal.Z).Unit
			local Clearance = Distance * -Dir:Dot(Flat)
			local Overlap = RADIUS + SKIN_WIDTH - Clearance

			-- slide: only push sideways, away from the wall
			if Overlap > 0 then
				Position += Flat * Overlap
			end
		end
	end

	return Position
end

-- height of the lowest ceiling above the head, nil if there is none
-- rays start at the lowest center we had this frame so a fast jump can't skip a thin ceiling
local function FindCeilingY(Root: Bvh.Node, Position: Vector3, LowestY: number): number?
	local Reach = (Position.Y - LowestY) + HEAD_OFFSET
	local Closest: number? = nil

	for _, Spot in Spots do
		local Origin = Vector3.new(Position.X + Spot.X, LowestY, Position.Z + Spot.Z)
		local Distance = Cast(Root, Origin, UP, Reach)
		if Distance then
			local HitY = LowestY + Distance
			if Closest == nil or HitY < Closest then
				Closest = HitY
			end
		end
	end

	return Closest
end

-- height of the highest floor under the feet, nil if there is none in reach
-- rays start a step above the HIGHEST feet we had this frame so falling fast can't skip a thin floor
local function FindGroundY(Root: Bvh.Node, Position: Vector3, StartCenterY: number): number?
	local FeetY = Position.Y - FEET_OFFSET
	local RayStartY = math.max(StartCenterY, Position.Y) - FEET_OFFSET + STEP_HEIGHT
	local Reach = (RayStartY - FeetY) + SNAP_DISTANCE
	local Best: number? = nil

	for _, Spot in Spots do
		local Origin = Vector3.new(Position.X + Spot.X, RayStartY, Position.Z + Spot.Z)
		local Distance, Normal = Cast(Root, Origin, DOWN, Reach)

		if Distance and Normal and Normal.Y >= MIN_FLOOR_NORMAL_Y then
			local GroundY = RayStartY - Distance
			if Best == nil or GroundY > Best then
				Best = GroundY
			end
		end
	end

	return Best
end

-- everything that needs rays: walls, then ceiling, then ground
local function SlideAndLand(
	Root: Bvh.Node,
	Position: Vector3,
	VelocityY: number,
	MoveDir: Vector3,
	StartCenterY: number
): (Vector3, number, boolean)
	Position = PushOutOfWalls(Root, Position, MoveDir)

	local CeilingY = FindCeilingY(Root, Position, math.min(StartCenterY, Position.Y))
	if CeilingY and Position.Y + HEAD_OFFSET > CeilingY then
		Position = Vector3.new(Position.X, CeilingY - HEAD_OFFSET, Position.Z)
		VelocityY = math.min(VelocityY, 0) -- bonk
	end

	-- ground last so it wins over the ceiling in tight spots. skipped while going up (jumping)
	if VelocityY <= 0 then
		local GroundY = FindGroundY(Root, Position, StartCenterY)
		if GroundY then
			return Vector3.new(Position.X, GroundY + FEET_OFFSET, Position.Z), 0, true
		end
	end

	return Position, VelocityY, false
end

-- if we fall for a long time with nothing under us, say why once instead of failing silently
local function WatchForVoid(Grounded: boolean, Position: Vector3, Dt: number, Root: Bvh.Node, Grid: HashGrid.HashGrid?)
	if Grounded then
		FallTime = 0
		return
	end

	FallTime += Dt
	if FallTime < VOID_WARN_SECONDS or HasWarnedAboutVoid then
		return
	end
	HasWarnedAboutVoid = true

	local Chunks = if Grid then Grid.BoxCount else -1
	warn(
		string.format(
			"[Collision] Falling for %.0fs with nothing to land on. Player at %s, world bounds %s to %s, "
				.. "grid chunks %d/%d. If the player is inside those bounds, geometry is missing from the grid "
				.. "or the BVH. Look for 'Maximum chunk capacity' or 'ECS is full' warnings.",
			FallTime,
			tostring(Position),
			tostring(Root.min),
			tostring(Root.max),
			Chunks,
			MAX_GRID_BOXES
		)
	)
end

--[[
	Call once per frame after the player has been moved horizontally.
	Position comes in with the horizontal move already applied and last frame's Y.
	Returns: new position, new vertical speed, grounded
]]
function Collision.Resolve(
	Position: Vector3,
	VelocityY: number,
	MoveDir: Vector3,
	Dt: number,
	Root: Bvh.Node?,
	Grid: HashGrid.HashGrid?
): (Vector3, number, boolean)
	-- world not built yet, don't fall through it
	if not Root then
		return Position, 0, false
	end

	local StartCenterY = Position.Y

	-- gravity
	VelocityY = math.max(VelocityY - GRAVITY * Dt, -MAX_FALL_SPEED)
	Position += Vector3.new(0, VelocityY * Dt, 0)

	-- broad phase: nothing close, skip every ray.
	-- the range grows with how far we fell so the old position is still covered
	local Reach = NEAR_RANGE + math.abs(Position.Y - StartCenterY)
	local Grounded = false
	if SomethingIsNear(Position, Reach, Grid) then
		Position, VelocityY, Grounded = SlideAndLand(Root, Position, VelocityY, MoveDir, StartCenterY)
	end

	WatchForVoid(Grounded, Position, Dt, Root, Grid)
	return Position, VelocityY, Grounded
end

--[=[
	Re-reads `PlayerCollisionRadius` and `SlideSkinWidth` from `PlayerPhysics` config and rebuilds
	the ray reach and the up/down probe spots. Called through the `Player` facade.
]=]
function Collision.Reconfigure()
	RADIUS = PlayerPhysicsConfig.PlayerCollisionRadius :: number
	SKIN_WIDTH = PlayerPhysicsConfig.SlideSkinWidth :: number
	WALL_RAY_LENGTH = (RADIUS + SKIN_WIDTH) / math.cos(math.pi / WALL_DIRECTIONS)

	local NewCorner = RADIUS * 0.7071
	Spots[2] = Vector3.new(NewCorner, 0, NewCorner)
	Spots[3] = Vector3.new(NewCorner, 0, -NewCorner)
	Spots[4] = Vector3.new(-NewCorner, 0, NewCorner)
	Spots[5] = Vector3.new(-NewCorner, 0, -NewCorner)
end

return Collision