--!strict
--!native
--!optimize 2

--[=[
	@class ViewCulling
	Frustum plane calculation, dominant foreground occluder prepass, single-entity culling,
	and front-to-back BVH candidate filtering.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage")
const RunService = game:GetService("RunService")

-- Libraries --
const SystemsConfigs = require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("SystemsConfigs"))
const ViewObserverCodec = require(script.Parent.ViewObserverCodec)
const CameraStore = if RunService:IsClient()
	then require(
		ReplicatedStorage:WaitForChild("Shared")
			:WaitForChild("Utilities")
			:WaitForChild("Render")
			:WaitForChild("Camera")
			:WaitForChild("CameraStore")
	)
	else nil

-- Configs --
const PADDING_AMOUNT = SystemsConfigs.CullingPaddingAmount :: number
const WIDTH = SystemsConfigs.RenderWidth :: number
const HEIGHT = SystemsConfigs.RenderHeight :: number
const ASPECT_RATIO = WIDTH / HEIGHT :: number
const BASE_TAN_Y = SystemsConfigs.CullingBaseTanY * PADDING_AMOUNT :: number
const BASE_TAN_X = BASE_TAN_Y * ASPECT_RATIO :: number
const BASE_BACK_PADDING = SystemsConfigs.CullingBaseBackPadding * PADDING_AMOUNT :: number
const RADIUS_PADDING_FACTOR = SystemsConfigs.CullingRadiusPaddingFactor * PADDING_AMOUNT :: number
const NEAR_CLIP = SystemsConfigs.CullingNearClip :: number
const FAR_CLIP = SystemsConfigs.CullingFarClip :: number
const OCCLUDER_INSCRIBED_FACTOR = SystemsConfigs.OccluderInscribedRadiusFactor :: number
const OCCLUDER_MIN_PROJ_RADIUS = SystemsConfigs.OccluderMinProjectedRadius :: number
const COMPONENT_STRIDE = SystemsConfigs.ECSComponentStride :: number
const PROPERTIES_STRIDE = SystemsConfigs.ECSPropertiesStride :: number
const DEFAULT_CAMERA_FOV = SystemsConfigs.DefaultCameraFOV :: number
const CULLING_REFERENCE_FOV = SystemsConfigs.CullingReferenceFOV :: number
const FLAG_IS_VISIBLE = bit32.lshift(1, 2) :: number

-- Variables --
local ViewOriginX, ViewOriginY, ViewOriginZ = 0 :: number, 0 :: number, 0 :: number
local ViewRightX, ViewRightY, ViewRightZ = 1 :: number, 0 :: number, 0 :: number
local ViewUpX, ViewUpY, ViewUpZ = 0 :: number, 1 :: number, 0 :: number
local ViewLookX, ViewLookY, ViewLookZ = 0 :: number, 0 :: number, -1 :: number
local ViewTanX = BASE_TAN_X :: number
local ViewTanY = BASE_TAN_Y :: number
local HasOccluder = false :: boolean
local OccFarZ = 0 :: number
local OccMinX, OccMaxX = 0 :: number, 0 :: number
local OccMinY, OccMaxY = 0 :: number, 0 :: number

-- Tables --
local ViewCulling = {
	ObserverPayloadBytes = ViewObserverCodec.ObserverPayloadBytes,
	GetObserverHead = ViewObserverCodec.GetObserverHead,
	ComputeBackPadding = ViewObserverCodec.ComputeBackPadding,
	PackClientObserverState = ViewObserverCodec.PackClientObserverState,
	StepObserverSync = ViewObserverCodec.StepObserverSync,
}

-- Functions --
-- ============================================================================
-- 1. FRUSTUM STATE UPDATES & PLANE PARAMETER ACCESSORS
-- ============================================================================

--[=[
	Updates cached frustum basis vectors, FOV tangents, and back-padded origin from world vectors.
	@param OriginX number -- World observer origin X.
	@param OriginY number -- World observer origin Y.
	@param OriginZ number -- World observer origin Z.
	@param LookX number -- Unit forward vector X.
	@param LookY number -- Unit forward vector Y.
	@param LookZ number -- Unit forward vector Z.
	@param UpX number -- Unit up vector X.
	@param UpY number -- Unit up vector Y.
	@param UpZ number -- Unit up vector Z.
	@param RightX number -- Unit right vector X.
	@param RightY number -- Unit right vector Y.
	@param RightZ number -- Unit right vector Z.
	@param ExtraBackPadding number -- Additional backward origin offset in studs.
	@param FovDegrees number -- Vertical field of view in degrees.
]=]
function ViewCulling.UpdateObserverFromVectors(
	OriginX: number, OriginY: number, OriginZ: number,
	LookX: number, LookY: number, LookZ: number,
	UpX: number, UpY: number, UpZ: number,
	RightX: number, RightY: number, RightZ: number,
	ExtraBackPadding: number, FovDegrees: number
)
	const FovScale = (if FovDegrees > 0 then FovDegrees else DEFAULT_CAMERA_FOV) / CULLING_REFERENCE_FOV :: number
	ViewTanY = BASE_TAN_Y * FovScale
	ViewTanX = ViewTanY * ASPECT_RATIO

	const TotalBackPadding = BASE_BACK_PADDING + math.max(0, ExtraBackPadding) :: number
	ViewOriginX = OriginX - LookX * TotalBackPadding
	ViewOriginY = OriginY - LookY * TotalBackPadding
	ViewOriginZ = OriginZ - LookZ * TotalBackPadding

	ViewRightX, ViewRightY, ViewRightZ = RightX, RightY, RightZ
	ViewUpX, ViewUpY, ViewUpZ = UpX, UpY, UpZ
	ViewLookX, ViewLookY, ViewLookZ = LookX, LookY, LookZ
	HasOccluder = false
end

--[=[
	Returns the active back-padded frustum origin, basis axes, half-tangents, and clip distances.
	@return (number, number, number, number, number, number, number, number, number, number, number, number, number, number, number, number) -- (OriginXYZ, LookXYZ, RightXYZ, UpXYZ, TanX, TanY, NearClip, FarClip).
]=]
function ViewCulling.GetFrustumParams(): (
	number, number, number,
	number, number, number,
	number, number, number,
	number, number, number,
	number, number, number, number
)
	return ViewOriginX, ViewOriginY, ViewOriginZ,
		ViewLookX, ViewLookY, ViewLookZ,
		ViewRightX, ViewRightY, ViewRightZ,
		ViewUpX, ViewUpY, ViewUpZ,
		ViewTanX, ViewTanY, NEAR_CLIP, FAR_CLIP
end

--[=[
	Updates the client frustum state from CameraStore and the simulated player position.
	@param PlayerPosition Vector3 -- Simulated local player world position.
]=]
function ViewCulling.UpdateClientView(PlayerPosition: Vector3)
	if not CameraStore then
		return
	end
	const CamTable = CameraStore.GetCameraTable()
	const CamCFrame = CamTable.CameraCFrame :: CFrame
	const CamPos, Look, Up, Right = CamCFrame.Position, CamCFrame.LookVector, CamCFrame.UpVector, CamCFrame.RightVector
	ViewCulling.UpdateObserverFromVectors(
		CamPos.X, CamPos.Y, CamPos.Z, Look.X, Look.Y, Look.Z, Up.X, Up.Y, Up.Z, Right.X, Right.Y, Right.Z,
		ViewObserverCodec.ComputeBackPadding(CamPos, PlayerPosition), CamTable.CameraFOV or DEFAULT_CAMERA_FOV
	)
end

--[=[
	Updates frustum state from CameraStore on the client or a server head BasePart fallback.
	@param Head BasePart? -- Optional character head BasePart for distance padding or server view fallback.
]=]
function ViewCulling.UpdateDynamicView(Head: BasePart?)
	if CameraStore then
		const CamTable = CameraStore.GetCameraTable()
		const CamCFrame = CamTable.CameraCFrame :: CFrame
		const CamPos, Look, Up, Right = CamCFrame.Position, CamCFrame.LookVector, CamCFrame.UpVector, CamCFrame.RightVector
		const ExtraBackPadding = if Head and Head.Parent then (CamPos - Head.Position).Magnitude * PADDING_AMOUNT else 0 :: number
		ViewCulling.UpdateObserverFromVectors(
			CamPos.X, CamPos.Y, CamPos.Z, Look.X, Look.Y, Look.Z, Up.X, Up.Y, Up.Z, Right.X, Right.Y, Right.Z,
			ExtraBackPadding, CamTable.CameraFOV or DEFAULT_CAMERA_FOV
		)
		return
	end
	if not Head then
		return
	end
	const HeadPos, HeadCF = Head.Position, Head.CFrame
	const Look, Up, Right = HeadCF.LookVector, HeadCF.UpVector, HeadCF.RightVector
	ViewCulling.UpdateObserverFromVectors(
		HeadPos.X, HeadPos.Y, HeadPos.Z, Look.X, Look.Y, Look.Z, Up.X, Up.Y, Up.Z, Right.X, Right.Y, Right.Z, 0, DEFAULT_CAMERA_FOV
	)
end

-- ============================================================================
-- 2. OCCLUDER PREPASS, BVH BATCH FILTERING & SINGLE-ENTITY CULLING
-- ============================================================================

--[=[
	Pre-scans all entities `[1 .. EntityCount]` to select the dominant foreground occluder.
	@param EntityCount number -- Total entity slots to scan.
	@param Positions buffer -- ECS Position buffer.
	@param Sizes buffer -- ECS Size buffer.
	@param Properties buffer -- ECS Properties buffer.
]=]
function ViewCulling.PrepassDominantOccluder(EntityCount: number, Positions: buffer, Sizes: buffer, Properties: buffer)
	HasOccluder = false
	local BestInscribedRadius = OCCLUDER_MIN_PROJ_RADIUS :: number
	const OrigX, OrigY, OrigZ = ViewOriginX, ViewOriginY, ViewOriginZ
	const LookX, LookY, LookZ = ViewLookX, ViewLookY, ViewLookZ
	const RightX, RightY, RightZ = ViewRightX, ViewRightY, ViewRightZ
	const UpX, UpY, UpZ = ViewUpX, ViewUpY, ViewUpZ

	for EntityIndex = 1, EntityCount do
		if not bit32.btest(buffer.readu32(Properties, (EntityIndex - 1) * PROPERTIES_STRIDE), FLAG_IS_VISIBLE) then
			continue
		end
		const Offset = (EntityIndex - 1) * COMPONENT_STRIDE :: number
		const RelX = buffer.readf32(Positions, Offset) - OrigX :: number
		const RelY = buffer.readf32(Positions, Offset + 4) - OrigY :: number
		const RelZ = buffer.readf32(Positions, Offset + 8) - OrigZ :: number
		const ForwardZ = RelX * LookX + RelY * LookY + RelZ * LookZ :: number
		if ForwardZ <= NEAR_CLIP or ForwardZ > FAR_CLIP then
			continue
		end

		const SizeX = buffer.readf32(Sizes, Offset) :: number
		const SizeY = buffer.readf32(Sizes, Offset + 4) :: number
		const SizeZ = buffer.readf32(Sizes, Offset + 8) :: number
		const ScaledMinAxis = math.min(SizeX, SizeY, SizeZ) * OCCLUDER_INSCRIBED_FACTOR :: number
		if ScaledMinAxis > BestInscribedRadius * ForwardZ then
			const InvZ = 1 / ForwardZ :: number
			const InscribedRadius = ScaledMinAxis * InvZ :: number
			const Radius = (SizeX + SizeY + SizeZ) * RADIUS_PADDING_FACTOR :: number
			const ProjX = (RelX * RightX + RelY * RightY + RelZ * RightZ) * InvZ :: number
			const ProjY = (RelX * UpX + RelY * UpY + RelZ * UpZ) * InvZ :: number
			BestInscribedRadius = InscribedRadius
			HasOccluder = true
			OccFarZ = ForwardZ + Radius
			OccMinX, OccMaxX = ProjX - InscribedRadius, ProjX + InscribedRadius
			OccMinY, OccMaxY = ProjY - InscribedRadius, ProjY + InscribedRadius
		end
	end
end

--[=[
	Pre-scans only BVH frustum candidate IDs to select the dominant foreground occluder.
	@param CandidateIds buffer -- Pre-allocated u32 candidate entity ID buffer.
	@param CandidateCount number -- Number of candidates in CandidateIds.
	@param Positions buffer -- ECS Position buffer.
	@param Sizes buffer -- ECS Size buffer.
	@param Properties buffer -- ECS Properties buffer.
]=]
function ViewCulling.PrepassDominantOccluderCandidates(
	CandidateIds: buffer,
	CandidateCount: number,
	Positions: buffer,
	Sizes: buffer,
	Properties: buffer
)
	HasOccluder = false
	local BestRadius = OCCLUDER_MIN_PROJ_RADIUS :: number
	const OrigX, OrigY, OrigZ = ViewOriginX, ViewOriginY, ViewOriginZ
	const LookX, LookY, LookZ = ViewLookX, ViewLookY, ViewLookZ
	const RightX, RightY, RightZ = ViewRightX, ViewRightY, ViewRightZ
	const UpX, UpY, UpZ = ViewUpX, ViewUpY, ViewUpZ

	for Idx = 0, CandidateCount - 1 do
		const EntityId = buffer.readu32(CandidateIds, Idx * 4) :: number
		if not bit32.btest(buffer.readu32(Properties, (EntityId - 1) * PROPERTIES_STRIDE), FLAG_IS_VISIBLE) then
			continue
		end
		const Offset = (EntityId - 1) * COMPONENT_STRIDE :: number
		const RelX = buffer.readf32(Positions, Offset) - OrigX :: number
		const RelY = buffer.readf32(Positions, Offset + 4) - OrigY :: number
		const RelZ = buffer.readf32(Positions, Offset + 8) - OrigZ :: number
		const ForwardZ = RelX * LookX + RelY * LookY + RelZ * LookZ :: number
		if ForwardZ <= NEAR_CLIP or ForwardZ > FAR_CLIP then
			continue
		end

		const SizeX = buffer.readf32(Sizes, Offset) :: number
		const SizeY = buffer.readf32(Sizes, Offset + 4) :: number
		const SizeZ = buffer.readf32(Sizes, Offset + 8) :: number
		const ScaledMinAxis = math.min(SizeX, SizeY, SizeZ) * OCCLUDER_INSCRIBED_FACTOR :: number
		if ScaledMinAxis > BestRadius * ForwardZ then
			const InvZ = 1 / ForwardZ :: number
			const InscribedRadius = ScaledMinAxis * InvZ :: number
			const Radius = (SizeX + SizeY + SizeZ) * RADIUS_PADDING_FACTOR :: number
			const ProjX = (RelX * RightX + RelY * RightY + RelZ * RightZ) * InvZ :: number
			const ProjY = (RelX * UpX + RelY * UpY + RelZ * UpZ) * InvZ :: number
			BestRadius = InscribedRadius
			HasOccluder = true
			OccFarZ = ForwardZ + Radius
			OccMinX, OccMaxX = ProjX - InscribedRadius, ProjX + InscribedRadius
			OccMinY, OccMaxY = ProjY - InscribedRadius, ProjY + InscribedRadius
		end
	end
end

--[=[
	Filters BVH frustum candidates using active view frustum & occluder bounds,
	emitting visible ObjectIds and ascending front-to-back depth keys (`ForwardZ - Radius`).
	@param CandidateIds buffer -- Pre-allocated u32 candidate ObjectId buffer.
	@param CandidateCount number -- Number of candidate IDs in CandidateIds.
	@param ActiveFlags buffer -- ECS active slot flag buffer.
	@param Positions buffer -- ECS Position buffer.
	@param Sizes buffer -- ECS Size buffer.
	@param Properties buffer -- ECS Properties buffer.
	@param OutObjectIds buffer -- Output u32 buffer of visible ObjectIds.
	@param OutDepths buffer -- Output f32 buffer of front depths (`ForwardZ - Radius`).
	@return (number, boolean) -- VisibleCount and true when ascending depth sort is required.
]=]
function ViewCulling.FilterCandidatesFrontToBack(
	CandidateIds: buffer,
	CandidateCount: number,
	ActiveFlags: buffer,
	Positions: buffer,
	Sizes: buffer,
	Properties: buffer,
	OutObjectIds: buffer,
	OutDepths: buffer
): (number, boolean)
	const OrigX, OrigY, OrigZ = ViewOriginX, ViewOriginY, ViewOriginZ
	const LookX, LookY, LookZ = ViewLookX, ViewLookY, ViewLookZ
	const RightX, RightY, RightZ = ViewRightX, ViewRightY, ViewRightZ
	const UpX, UpY, UpZ = ViewUpX, ViewUpY, ViewUpZ
	const TanX, TanY = ViewTanX, ViewTanY
	const ActiveOccluder, CurOccFarZ = HasOccluder, OccFarZ
	const CurOccMinX, CurOccMaxX, CurOccMinY, CurOccMaxY = OccMinX, OccMaxX, OccMinY, OccMaxY

	local VisibleCount = 0 :: number
	local PrevDepth = -math.huge :: number
	local PrevId = 0 :: number
	local NeedsSort = false :: boolean

	for Idx = 0, CandidateCount - 1 do
		const ObjId = buffer.readu32(CandidateIds, Idx * 4) :: number
		if buffer.readu8(ActiveFlags, ObjId - 1) == 0 then
			continue
		end
		if not bit32.btest(buffer.readu32(Properties, (ObjId - 1) * PROPERTIES_STRIDE), FLAG_IS_VISIBLE) then
			continue
		end

		const Offset = (ObjId - 1) * COMPONENT_STRIDE :: number
		const RelX = buffer.readf32(Positions, Offset) - OrigX :: number
		const RelY = buffer.readf32(Positions, Offset + 4) - OrigY :: number
		const RelZ = buffer.readf32(Positions, Offset + 8) - OrigZ :: number
		const SizeX = buffer.readf32(Sizes, Offset) :: number
		const SizeY = buffer.readf32(Sizes, Offset + 4) :: number
		const SizeZ = buffer.readf32(Sizes, Offset + 8) :: number

		const Radius = (SizeX + SizeY + SizeZ) * RADIUS_PADDING_FACTOR :: number
		const ForwardZ = RelX * LookX + RelY * LookY + RelZ * LookZ :: number
		if ForwardZ + Radius < NEAR_CLIP or ForwardZ - Radius > FAR_CLIP then
			continue
		end

		const LocalX = RelX * RightX + RelY * RightY + RelZ * RightZ :: number
		const LocalY = RelX * UpX + RelY * UpY + RelZ * UpZ :: number
		if math.abs(LocalX) - Radius > ForwardZ * TanX or math.abs(LocalY) - Radius > ForwardZ * TanY then
			continue
		end

		const FrontDepth = ForwardZ - Radius :: number
		if ActiveOccluder and FrontDepth > CurOccFarZ then
			const InvZ = 1 / math.max(NEAR_CLIP, ForwardZ) :: number
			const ProjRadius = Radius * InvZ :: number
			const ProjX = LocalX * InvZ :: number
			const ProjY = LocalY * InvZ :: number
			if
				ProjX - ProjRadius >= CurOccMinX
				and ProjX + ProjRadius <= CurOccMaxX
				and ProjY - ProjRadius >= CurOccMinY
				and ProjY + ProjRadius <= CurOccMaxY
			then
				continue
			end
		end

		if FrontDepth < PrevDepth or (FrontDepth == PrevDepth and ObjId < PrevId) then
			NeedsSort = true
		end
		PrevDepth = FrontDepth
		PrevId = ObjId

		const WriteOffset = VisibleCount * 4 :: number
		buffer.writeu32(OutObjectIds, WriteOffset, ObjId)
		buffer.writef32(OutDepths, WriteOffset, FrontDepth)
		VisibleCount += 1
	end

	return VisibleCount, NeedsSort
end

--[=[
	Tests whether a single 1-based entity is outside the active frustum or occluded by the dominant occluder.
	@param EntityIndex number -- 1-based ECS entity index.
	@param Positions buffer -- ECS Position buffer.
	@param Sizes buffer -- ECS Size buffer.
	@return boolean -- True when the entity is culled.
]=]
function ViewCulling.IsEntityCulled(EntityIndex: number, Positions: buffer, Sizes: buffer): boolean
	const Offset = (EntityIndex - 1) * COMPONENT_STRIDE :: number
	if Offset < 0 or Offset + COMPONENT_STRIDE > buffer.len(Positions) or Offset + COMPONENT_STRIDE > buffer.len(Sizes) then
		return true
	end
	const RelX = buffer.readf32(Positions, Offset) - ViewOriginX :: number
	const RelY = buffer.readf32(Positions, Offset + 4) - ViewOriginY :: number
	const RelZ = buffer.readf32(Positions, Offset + 8) - ViewOriginZ :: number
	const SizeX = buffer.readf32(Sizes, Offset) :: number
	const SizeY = buffer.readf32(Sizes, Offset + 4) :: number
	const SizeZ = buffer.readf32(Sizes, Offset + 8) :: number

	const Radius = (SizeX + SizeY + SizeZ) * RADIUS_PADDING_FACTOR :: number
	const ForwardZ = RelX * ViewLookX + RelY * ViewLookY + RelZ * ViewLookZ :: number
	if ForwardZ + Radius < NEAR_CLIP or ForwardZ - Radius > FAR_CLIP then
		return true
	end

	const LocalX = RelX * ViewRightX + RelY * ViewRightY + RelZ * ViewRightZ :: number
	const LocalY = RelX * ViewUpX + RelY * ViewUpY + RelZ * ViewUpZ :: number
	if math.abs(LocalX) - Radius > ForwardZ * ViewTanX or math.abs(LocalY) - Radius > ForwardZ * ViewTanY then
		return true
	end

	if HasOccluder and ForwardZ - Radius > OccFarZ then
		const InvZ = 1 / math.max(NEAR_CLIP, ForwardZ) :: number
		const ProjRadius = Radius * InvZ :: number
		const ProjX = LocalX * InvZ :: number
		const ProjY = LocalY * InvZ :: number
		if
			ProjX - ProjRadius >= OccMinX
			and ProjX + ProjRadius <= OccMaxX
			and ProjY - ProjRadius >= OccMinY
			and ProjY + ProjRadius <= OccMaxY
		then
			return true
		end
	end

	return false
end

return ViewCulling
