--!strict

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local SharedFolder = ReplicatedStorage:WaitForChild("Shared")
local ConfigsFolder = SharedFolder:WaitForChild("Configs")
local SystemsFolder = SharedFolder:WaitForChild("Systems")

local Bvh = require(SystemsFolder:WaitForChild("Bvh"))
local Configs = require(game:GetService("ReplicatedStorage"):WaitForChild("SharedGameplay"):WaitForChild("Configs"):WaitForChild("PlayerPhysics"))

local PlayerPhysics = {}

export type VerticalCheckResult = {
	Valid: boolean,
	Position: Vector3,
	Grounded: boolean,
	Headroom: number,
}

export type HorizontalHitInfo = {
	HitCount: number,
	Normal: Vector3,
	ClosestDistance: number,
	ClosestDirection: Vector3,
	StepUpHeight: number,
}

local DOWN_DIRECTION = Vector3.new(0, -1, 0)
local UP_DIRECTION = Vector3.new(0, 1, 0)
local EPSILON = 1e-4

-- Precompute unit directions evenly distributed across the horizontal (XZ) plane.
local HORIZONTAL_RAY_COUNT = math.max(1, Configs.HorizontalRayCount)
local HORIZONTAL_DIRECTIONS: { Vector3 } = table.create(HORIZONTAL_RAY_COUNT)
for Index = 1, HORIZONTAL_RAY_COUNT do
	local Angle = ((Index - 1) / HORIZONTAL_RAY_COUNT) * (math.pi * 2)
	HORIZONTAL_DIRECTIONS[Index] = Vector3.new(math.cos(Angle), 0, math.sin(Angle))
end

local function ComputeSpringAlpha(Dt: number): number
	if Dt <= 0 then
		return 1
	end
	return math.clamp(1 - math.exp(-Configs.StepSpringStiffness * Dt), 0, 1)
end

local function FlattenHorizontal(Vec: Vector3): Vector3
	return Vector3.new(Vec.X, 0, Vec.Z)
end

-- Always projects a downward (bottom) raycast and an upward (top) raycast from the player
-- to validate vertical clearance and smoothly step over small floor changes within the spring open range.
local function EvaluateVerticalClearance(Position: Vector3, Dt: number, BvhRoot: Bvh.Node): VerticalCheckResult
	local BottomRayLength = Configs.BottomRayDistance + Configs.BottomDropOpenRange
	local BottomHit, BottomDist = Bvh.raycast(BvhRoot, Position, DOWN_DIRECTION, BottomRayLength)

	local TopProbeLength = Configs.TopRayDistance + Configs.BottomStepOpenRange
	local TopHit, TopDist = Bvh.raycast(BvhRoot, Position, UP_DIRECTION, TopProbeLength)

	local Headroom = if TopHit and TopDist then (TopDist - Configs.TopRayDistance) else math.huge
	local SpringAlpha = ComputeSpringAlpha(Dt)
	local VerticalOffset = 0
	local Grounded = false

	-- Evaluate ceiling clearance first (upper raycast).
	if TopHit and TopDist and TopDist < Configs.TopRayDistance then
		local CeilingIntrusion = Configs.TopRayDistance - TopDist
		if CeilingIntrusion > Configs.TopStepOpenRange then
			return {
				Valid = false,
				Position = Position,
				Grounded = false,
				Headroom = Headroom,
			}
		end

		-- Minor ceiling intrusion within the spring open range: yield gently downward if bottom allows.
		local BottomClearance = if BottomHit and BottomDist
			then (BottomDist - (Configs.BottomRayDistance - Configs.BottomStepOpenRange))
			else math.huge
		if BottomClearance < CeilingIntrusion then
			return {
				Valid = false,
				Position = Position,
				Grounded = BottomHit ~= nil,
				Headroom = Headroom,
			}
		end

		VerticalOffset -= CeilingIntrusion * SpringAlpha
	end

	-- Evaluate floor clearance and step-over spring open range (bottom raycast).
	if BottomHit and BottomDist then
		Grounded = true
		local FloorDelta = Configs.BottomRayDistance - BottomDist

		if FloorDelta > 0 then
			-- Floor is higher than nominal feet level: allow passing if within BottomStepOpenRange and headroom permits.
			if FloorDelta > Configs.BottomStepOpenRange then
				return {
					Valid = false,
					Position = Position,
					Grounded = true,
					Headroom = Headroom,
				}
			end

			if Headroom + Configs.TopStepOpenRange < FloorDelta then
				return {
					Valid = false,
					Position = Position,
					Grounded = true,
					Headroom = Headroom,
				}
			end

			VerticalOffset += FloorDelta * SpringAlpha
		elseif FloorDelta < 0 and math.abs(FloorDelta) <= Configs.BottomDropOpenRange then
			-- Slight drop within the spring open range: smoothly settle downward onto the floor.
			VerticalOffset += FloorDelta * SpringAlpha
		end
	end

	return {
		Valid = true,
		Position = Position + Vector3.new(0, VerticalOffset, 0),
		Grounded = Grounded,
		Headroom = math.max(0, Headroom - math.max(0, VerticalOffset)),
	}
end

-- Fires 20 horizontal rays in all directions around the player.
-- Obstacles low enough to fit inside the bottom/top spring step-over range are ignored so the player can pass them.
local function CastHorizontalRays(Position: Vector3, Headroom: number, BvhRoot: Bvh.Node): HorizontalHitInfo
	local RayOrigin = Position + Vector3.new(0, Configs.HorizontalRayHeightOffset, 0)
	local CanStepOver = Headroom > EPSILON
	local StepProbeOrigin = RayOrigin + Vector3.new(0, Configs.BottomStepOpenRange, 0)

	local HitCount = 0
	local AccumulatedNormal = Vector3.zero
	local ClosestDistance = math.huge
	local ClosestNormal = Vector3.zero
	local ClosestDirection = Vector3.zero
	local MaxStepUpHeight = 0

	for Index = 1, HORIZONTAL_RAY_COUNT do
		local Dir = HORIZONTAL_DIRECTIONS[Index]
		local Hit, Distance = Bvh.raycast(BvhRoot, RayOrigin, Dir, Configs.PlayerCollisionRadius)

		if Hit and Distance then
			-- If this obstacle is shorter than the step-over open range and we have headroom,
			-- do not block horizontal movement on it and compute how far up the player should rise.
			if CanStepOver then
				local HighHit = Bvh.raycast(BvhRoot, StepProbeOrigin, Dir, Configs.PlayerCollisionRadius)
				if not HighHit then
					local StepDownOrigin = Vector3.new(
						Hit.position.X + Dir.X * Configs.SlideSkinWidth,
						Position.Y + Configs.BottomStepOpenRange,
						Hit.position.Z + Dir.Z * Configs.SlideSkinWidth
					)
					local StepDownLength = Configs.BottomRayDistance + Configs.BottomStepOpenRange
					local StepDownHit = Bvh.raycast(BvhRoot, StepDownOrigin, DOWN_DIRECTION, StepDownLength)

					local StepUpAmount = 0
					if StepDownHit then
						StepUpAmount = (StepDownHit.position.Y + Configs.BottomRayDistance) - Position.Y
					else
						StepUpAmount = Configs.BottomStepOpenRange
					end

					local MaxAllowedLift = math.min(Configs.BottomStepOpenRange, Headroom + Configs.TopStepOpenRange)
					if StepUpAmount > 0 and StepUpAmount <= MaxAllowedLift then
						MaxStepUpHeight = math.max(MaxStepUpHeight, StepUpAmount)
					end
					continue
				end
			end

			HitCount += 1

			-- Ensure the triangle normal faces back toward the player regardless of triangle winding.
			local Normal = Hit.normal
			if Normal:Dot(Dir) > 0 then
				Normal = -Normal
			end

			local FlatNormal = FlattenHorizontal(Normal)
			if FlatNormal.Magnitude > EPSILON then
				FlatNormal = FlatNormal.Unit
			else
				FlatNormal = -Dir
			end

			local Weight = math.max(Configs.PlayerCollisionRadius - Distance, EPSILON)
			AccumulatedNormal += FlatNormal * Weight

			if Distance < ClosestDistance then
				ClosestDistance = Distance
				ClosestNormal = FlatNormal
				ClosestDirection = Dir
			end
		end
	end

	local ResolvedNormal = ClosestNormal
	if HitCount > 1 and AccumulatedNormal.Magnitude > EPSILON then
		ResolvedNormal = AccumulatedNormal.Unit
	end

	return {
		HitCount = HitCount,
		Normal = ResolvedNormal,
		ClosestDistance = ClosestDistance,
		ClosestDirection = ClosestDirection,
		StepUpHeight = MaxStepUpHeight,
	}
end

-- Computes a sliding direction offset when horizontal ray(s) hit a surface.
local function ComputeSlideDirection(MoveDir: Vector3, WallNormal: Vector3): Vector3
	local IntoWall = MoveDir:Dot(WallNormal)
	if IntoWall >= 0 then
		return MoveDir
	end

	-- Remove the component of movement pushing into the wall to produce a tangent slide direction.
	local DirectionOffset = -WallNormal * IntoWall
	return MoveDir + DirectionOffset
end

function PlayerPhysics.ApplyMovement(
	CurrentPosition: Vector3,
	MoveDir: Vector3,
	Dt: number,
	BvhRoot: Bvh.Node?
): (Vector3, Vector3)
	local SafeDt = math.max(Dt or 0, 0)
	local FlatMoveDir = FlattenHorizontal(MoveDir)
	if FlatMoveDir.Magnitude > EPSILON then
		FlatMoveDir = FlatMoveDir.Unit
	else
		FlatMoveDir = Vector3.zero
	end

	local MoveDistance = Configs.MoveSpeed * SafeDt
	local CandidatePosition = CurrentPosition + FlatMoveDir * MoveDistance

	if not BvhRoot then
		return CandidatePosition, FlatMoveDir
	end

	-- 1. Always project bottom and top raycasts at the candidate position.
	local VerticalResult = EvaluateVerticalClearance(CandidatePosition, SafeDt, BvhRoot)
	if not VerticalResult.Valid then
		-- Candidate horizontal step hit a vertical barrier outside the spring open range;
		-- stay horizontally in place and still evaluate vertical raycasts at CurrentPosition.
		local FallbackVertical = EvaluateVerticalClearance(CurrentPosition, SafeDt, BvhRoot)
		return FallbackVertical.Position, Vector3.zero
	end

	CandidatePosition = VerticalResult.Position

	-- 2. Fire 20 horizontal rays in all directions to validate horizontal clearance and compute sliding.
	local ActiveMoveDir = FlatMoveDir
	local ActivePosition = CandidatePosition
	local ActiveHeadroom = VerticalResult.Headroom
	local SpringAlpha = ComputeSpringAlpha(SafeDt)

	for _ = 1, Configs.MaxSlideIterations do
		local HorizontalHits = CastHorizontalRays(ActivePosition, ActiveHeadroom, BvhRoot)

		if HorizontalHits.StepUpHeight > 0 then
			local StepLift = HorizontalHits.StepUpHeight * SpringAlpha
			ActivePosition += Vector3.new(0, StepLift, 0)
			ActiveHeadroom = math.max(0, ActiveHeadroom - StepLift)
		end

		if HorizontalHits.HitCount == 0 then
			return ActivePosition, ActiveMoveDir
		end

		-- One or more rays hit: compute a new direction offset from the hit normal to enable sliding.
		local WallNormal = HorizontalHits.Normal
		local SlideDir = ComputeSlideDirection(ActiveMoveDir, WallNormal)
		local Penetration = (Configs.PlayerCollisionRadius + Configs.SlideSkinWidth) - HorizontalHits.ClosestDistance
		local DeltaFromCurrent = FlattenHorizontal(ActivePosition - CurrentPosition):Dot(WallNormal)
		local RemainingPenetration = Penetration + DeltaFromCurrent
		local PushOut = if RemainingPenetration > 0 then WallNormal * RemainingPenetration else Vector3.zero

		local SlidHorizontalPosition = Vector3.new(CurrentPosition.X, ActivePosition.Y, CurrentPosition.Z)
			+ SlideDir * MoveDistance
			+ PushOut

		local SlidVertical = EvaluateVerticalClearance(SlidHorizontalPosition, SafeDt, BvhRoot)
		if not SlidVertical.Valid then
			local FallbackVertical = EvaluateVerticalClearance(CurrentPosition, SafeDt, BvhRoot)
			return FallbackVertical.Position, Vector3.zero
		end

		ActiveMoveDir = SlideDir
		ActivePosition = SlidVertical.Position
		ActiveHeadroom = SlidVertical.Headroom
	end

	-- Final validation after slide iterations so the player never clips into tight corners.
	local FinalHorizontalCheck = CastHorizontalRays(ActivePosition, ActiveHeadroom, BvhRoot)
	if FinalHorizontalCheck.HitCount == 0 then
		if FinalHorizontalCheck.StepUpHeight > 0 then
			ActivePosition += Vector3.new(0, FinalHorizontalCheck.StepUpHeight * SpringAlpha, 0)
		end
		return ActivePosition, ActiveMoveDir
	end

	local FallbackVertical = EvaluateVerticalClearance(CurrentPosition, SafeDt, BvhRoot)
	return FallbackVertical.Position, Vector3.zero
end

return PlayerPhysics
