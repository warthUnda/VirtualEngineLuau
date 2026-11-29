--!strict
--!native
--!optimize 2

--[=[
	@class CameraHelper
	Mathematical utility functions for camera orthonormal basis matrix construction,
	mouse pitch/yaw input clamping, and BVH-accelerated world occlusion raycasting.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Libraries --
const BVH = require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Systems"):WaitForChild("Bvh"))

-- Configs --
const TWO_PI = math.pi * 2 :: number

-- Tables --
local CameraHelper = {}

-- Functions --
-- ============================================================================
-- 1. SINGLE-PLAYER CAMERA MATH & BVH OCCLUSION
-- ============================================================================

--[=[
	Constructs an orthonormal rotation CFrame from camera basis direction vectors.
	@param LookVector Vector3 -- Camera forward direction.
	@param UpVector Vector3 -- Camera upward direction.
	@param RightVector Vector3 -- Camera rightward direction.
	@return CFrame -- Rotation CFrame centered at Vector3.zero.
]=]
function CameraHelper.VectorsToRotation(LookVector: Vector3, UpVector: Vector3, RightVector: Vector3): CFrame
	const BackAxis = -LookVector.Unit :: Vector3
	const UpAxis = UpVector.Unit :: Vector3
	const RightAxis = RightVector.Unit :: Vector3
	return CFrame.fromMatrix(Vector3.zero, RightAxis, UpAxis, BackAxis)
end

--[=[
	Computes clamped yaw/pitch rotation from a single-player mouse delta.
	Linear: every pixel turns the camera by the same amount, no matter how fast the mouse moves.
	@param CurrentRotation Vector2 -- Current yaw (X) and pitch (Y) in radians.
	@param InputDelta Vector3 -- Pointer movement delta in pixels.
	@param MaxPitchRad number -- Maximum pitch magnitude in radians.
	@param Sensitivity number -- Radians of turn per pixel.
	@return Vector2 -- Updated (yaw, pitch) rotation in radians. Yaw is wrapped to -pi..pi, pitch is clamped.
]=]
function CameraHelper.ComputeLookRotation(
	CurrentRotation: Vector2,
	InputDelta: Vector3,
	MaxPitchRad: number,
	Sensitivity: number
): Vector2
	const Yaw = CurrentRotation.X - InputDelta.X * Sensitivity :: number
	const Pitch = math.clamp(CurrentRotation.Y - InputDelta.Y * Sensitivity, -MaxPitchRad, MaxPitchRad) :: number

	-- keep yaw small so it never loses float precision after lots of spinning
	const WrappedYaw = (Yaw + math.pi) % TWO_PI - math.pi :: number
	return Vector2.new(WrappedYaw, Pitch)
end

--[=[
	Ray-casts from camera focus origin toward desired camera position to pull the camera in front of BVH geometry.
	@param Origin Vector3 -- World-space focus origin.
	@param Direction Vector3 -- Desired offset vector from Origin to camera.
	@param ProvidedBvhRoot BVH.Node? -- Optional BVH root node for occlusion raycasting.
	@return Vector3 -- Clamped world-space camera position.
]=]
function CameraHelper.RaycastWorld(Origin: Vector3, Direction: Vector3, ProvidedBvhRoot: BVH.Node?): Vector3
	const DirMag = Direction.Magnitude :: number
	if DirMag <= 1e-5 then
		return Origin
	end

	if not ProvidedBvhRoot then
		return Origin + Direction
	end

	const Hit, HitDistance = BVH.raycast(ProvidedBvhRoot, Origin, Direction, DirMag)
	if Hit and HitDistance then
		return Origin + Direction * ((HitDistance * 0.9) / DirMag)
	end
	return Origin + Direction
end

return CameraHelper