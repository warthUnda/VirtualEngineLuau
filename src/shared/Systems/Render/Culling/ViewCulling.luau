--!strict
--!optimize 2

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const ConfigsFolder = SharedFolder:WaitForChild("Configs")

-- Libraries --
const RenderConfig = require(ConfigsFolder:WaitForChild("RenderConfig"))
const CameraConfig =
	require(ReplicatedStorage:WaitForChild("SharedGameplay"):WaitForChild("Configs"):WaitForChild("CameraConfig"))
const EcsConfigs = require(ConfigsFolder:WaitForChild("EcsConfigs"))
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const SettingsComponent = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Ecs"))
const EntityBvh = require(script.Parent:WaitForChild("EntityBvh"))
const ViewCullingHelper = require(script.Parent:WaitForChild("ViewCullingHelper"))

-- Configs --
local PADDING_AMOUNT = RenderConfig.CullingPaddingAmount :: number
const ASPECT_RATIO = (RenderConfig.RenderWidth / RenderConfig.RenderHeight) :: number
local BASE_TAN_Y = math.tan(math.rad(RenderConfig.CullingReferenceFOV :: number) * 0.5) * PADDING_AMOUNT :: number
local BASE_TAN_X = BASE_TAN_Y * ASPECT_RATIO :: number
local BASE_BACK_PADDING = RenderConfig.CullingBaseBackPadding * PADDING_AMOUNT :: number
local RADIUS_PADDING_FACTOR = RenderConfig.CullingRadiusPaddingFactor * PADDING_AMOUNT :: number
local NEAR_CLIP, FAR_CLIP = RenderConfig.CullingNearClip :: number, RenderConfig.CullingFarClip :: number
local OCCLUDER_INSCRIBED_FACTOR = RenderConfig.OccluderInscribedRadiusFactor :: number
local OCCLUDER_MIN_PROJ_RADIUS = RenderConfig.OccluderMinProjectedRadius :: number
local CULLING_REFERENCE_FOV = RenderConfig.CullingReferenceFOV :: number
local SORT_STACK_BYTES = RenderConfig.CleanerSortStackDepth * 8 :: number

const COMPONENT_STRIDE = EcsConfigs.PositionStride :: number
const SETTINGS_STRIDE = EcsConfigs.SettingsStride :: number
const RENDER_MASK = SettingsComponent.RenderMask :: number
const SHAPE_ID_SHIFT = SettingsComponent.ShapeIdBitOffset :: number
const MAX_SHAPE_ID = SettingsComponent.MaxShapeId :: number
const SHAPE_CUBE, SHAPE_PLANE = 0 :: number, 4 :: number

export type CameraQuery = {
	Pos: vector, Right: vector, Up: vector, Look: vector, GuardBandX: number, GuardBandY: number,
}

-- Variables --
local ViewOriginX, ViewOriginY, ViewOriginZ = 0 :: number, 0 :: number, 0 :: number
local ViewRightX, ViewRightY, ViewRightZ = 1 :: number, 0 :: number, 0 :: number
local ViewUpX, ViewUpY, ViewUpZ = 0 :: number, 1 :: number, 0 :: number
local ViewLookX, ViewLookY, ViewLookZ = 0 :: number, 0 :: number, -1 :: number
local ViewTanX, ViewTanY = BASE_TAN_X, BASE_TAN_Y
local HasOccluder = false :: boolean
local OccFarZ, OccMinX, OccMaxX, OccMinY, OccMaxY = 0, 0, 0, 0, 0
local ScratchCap = 0 :: number

-- Buffers
local SortedIds = buffer.create(0) :: buffer
local SortedDepths = buffer.create(0) :: buffer
local CandForwardZ = buffer.create(0) :: buffer
local CandRadii = buffer.create(0) :: buffer
local SortStack = buffer.create(SORT_STACK_BYTES) :: buffer

-- Tables --
local SubScratch: ViewCullingHelper.SubScratch = {
	Capacity = 0, SubCount = 0, SubPositions = buffer.create(0), SubSizes = buffer.create(0),
	SubParentIdxs = buffer.create(0), MassiveIdxs = buffer.create(0), MassiveDepths = buffer.create(0),
}

local ViewCulling = {
	SortAscendingByDepth = ViewCullingHelper.SortAscendingByDepth,
}

-- Local Functions --
local function EnsureScratchCapacity(Needed: number)
	if Needed <= ScratchCap then return end
	const NextCap = math.max(64, Needed * 2) :: number
	const OldIds, OldDepths, PrevCap = SortedIds, SortedDepths, ScratchCap
	ScratchCap = NextCap
	SortedIds, SortedDepths = buffer.create(NextCap * 4), buffer.create(NextCap * 4)
	if PrevCap > 0 then
		buffer.copy(SortedIds, 0, OldIds, 0, PrevCap * 4)
		buffer.copy(SortedDepths, 0, OldDepths, 0, PrevCap * 4)
	end
	CandForwardZ, CandRadii = buffer.create(NextCap * 4), buffer.create(NextCap * 4)
	if SubScratch.Capacity > 0 then
		SubScratch.Capacity = NextCap
		SubScratch.SubPositions = buffer.create(NextCap * COMPONENT_STRIDE)
		SubScratch.SubSizes = buffer.create(NextCap * COMPONENT_STRIDE)
		SubScratch.SubParentIdxs = buffer.create(NextCap * 4)
		SubScratch.MassiveIdxs = buffer.create(NextCap * 4)
		SubScratch.MassiveDepths = buffer.create(NextCap * 4)
	end
end

-- Functions --
-- ============================================================================
-- 1. OBSERVER FRUSTUM QUERIES
-- ============================================================================

--[=[
	Updates observer frustum parameters for server/standalone `IsEntityCulled` queries.
	@param OriginX number -- Observer X position.
	@param OriginY number -- Observer Y position.
	@param OriginZ number -- Observer Z position.
	@param LookX number -- Observer forward X component.
	@param LookY number -- Observer forward Y component.
	@param LookZ number -- Observer forward Z component.
	@param UpX number -- Observer up X component.
	@param UpY number -- Observer up Y component.
	@param UpZ number -- Observer up Z component.
	@param RightX number -- Observer right X component.
	@param RightY number -- Observer right Y component.
	@param RightZ number -- Observer right Z component.
	@param ExtraBackPadding number -- Additional near-plane pull-back padding.
	@param FovDegrees number -- Observer vertical FOV in degrees.
]=]
function ViewCulling.UpdateObserverFromVectors(
	OriginX: number, OriginY: number, OriginZ: number,
	LookX: number, LookY: number, LookZ: number,
	UpX: number, UpY: number, UpZ: number,
	RightX: number, RightY: number, RightZ: number,
	ExtraBackPadding: number, FovDegrees: number
)
	const FovScale = (if FovDegrees > 0 then FovDegrees else CameraConfig.DefaultCameraFOV :: number) / CULLING_REFERENCE_FOV :: number
	ViewTanY = BASE_TAN_Y * FovScale
	ViewTanX = ViewTanY * ASPECT_RATIO
	const TotalBackPadding = BASE_BACK_PADDING + math.max(0, ExtraBackPadding) :: number
	ViewOriginX, ViewOriginY, ViewOriginZ = OriginX - LookX * TotalBackPadding, OriginY - LookY * TotalBackPadding, OriginZ - LookZ * TotalBackPadding
	ViewRightX, ViewRightY, ViewRightZ = RightX, RightY, RightZ
	ViewUpX, ViewUpY, ViewUpZ = UpX, UpY, UpZ
	ViewLookX, ViewLookY, ViewLookZ = LookX, LookY, LookZ
	HasOccluder = false
end

--[=[
	Finds the single largest foreground inscribed occluder across `[1 .. EntityCount]`.
	@param EntityCount number -- Number of active entities to scan.
	@param Positions buffer -- Entity position buffer.
	@param Sizes buffer -- Entity size buffer.
	@param Settings buffer -- Entity settings bitfield buffer.
]=]
function ViewCulling.PrepassDominantOccluder(EntityCount: number, Positions: buffer, Sizes: buffer, Settings: buffer)
	HasOccluder = false
	local BestInscribedRadius = OCCLUDER_MIN_PROJ_RADIUS :: number
	for EntityIndex = 1, EntityCount do
		if bit32.band(buffer.readu32(Settings, (EntityIndex - 1) * SETTINGS_STRIDE), RENDER_MASK) ~= RENDER_MASK then continue end
		const Offset = (EntityIndex - 1) * COMPONENT_STRIDE :: number
		const RelX, RelY, RelZ = buffer.readf32(Positions, Offset) - ViewOriginX, buffer.readf32(Positions, Offset + 4) - ViewOriginY, buffer.readf32(Positions, Offset + 8) - ViewOriginZ
		const ForwardZ = RelX * ViewLookX + RelY * ViewLookY + RelZ * ViewLookZ :: number
		if ForwardZ <= NEAR_CLIP or ForwardZ > FAR_CLIP then continue end
		const SizeX, SizeY, SizeZ = buffer.readf32(Sizes, Offset), buffer.readf32(Sizes, Offset + 4), buffer.readf32(Sizes, Offset + 8)
		const ScaledMinAxis = math.min(SizeX, SizeY, SizeZ) * OCCLUDER_INSCRIBED_FACTOR :: number
		if ScaledMinAxis <= BestInscribedRadius * ForwardZ then continue end
		const InvZ = 1 / ForwardZ :: number
		const InscribedRadius = ScaledMinAxis * InvZ :: number
		const ProjX = (RelX * ViewRightX + RelY * ViewRightY + RelZ * ViewRightZ) * InvZ :: number
		const ProjY = (RelX * ViewUpX + RelY * ViewUpY + RelZ * ViewUpZ) * InvZ :: number
		BestInscribedRadius, HasOccluder = InscribedRadius, true
		OccFarZ = ForwardZ + (SizeX + SizeY + SizeZ) * RADIUS_PADDING_FACTOR
		OccMinX, OccMaxX, OccMinY, OccMaxY = ProjX - InscribedRadius, ProjX + InscribedRadius, ProjY - InscribedRadius, ProjY + InscribedRadius
	end
end

--[=[
	Returns whether `EntityIndex` (1-based) falls outside the observer frustum or behind the dominant occluder.
	@param EntityIndex number -- 1-based entity slot index.
	@param Positions buffer -- Entity position buffer.
	@param Sizes buffer -- Entity size buffer.
	@return boolean -- True when the entity is culled.
]=]
function ViewCulling.IsEntityCulled(EntityIndex: number, Positions: buffer, Sizes: buffer): boolean
	const Offset = (EntityIndex - 1) * COMPONENT_STRIDE :: number
	if Offset < 0 or Offset + COMPONENT_STRIDE > buffer.len(Positions) or Offset + COMPONENT_STRIDE > buffer.len(Sizes) then return true end
	const RelX, RelY, RelZ = buffer.readf32(Positions, Offset) - ViewOriginX, buffer.readf32(Positions, Offset + 4) - ViewOriginY, buffer.readf32(Positions, Offset + 8) - ViewOriginZ
	const SizeX, SizeY, SizeZ = buffer.readf32(Sizes, Offset), buffer.readf32(Sizes, Offset + 4), buffer.readf32(Sizes, Offset + 8)
	const Radius = (SizeX + SizeY + SizeZ) * RADIUS_PADDING_FACTOR :: number
	const ForwardZ = RelX * ViewLookX + RelY * ViewLookY + RelZ * ViewLookZ :: number
	if ForwardZ + Radius < NEAR_CLIP or ForwardZ - Radius > FAR_CLIP then return true end
	const LocalX = RelX * ViewRightX + RelY * ViewRightY + RelZ * ViewRightZ :: number
	const LocalY = RelX * ViewUpX + RelY * ViewUpY + RelZ * ViewUpZ :: number
	if math.abs(LocalX) - Radius > ForwardZ * ViewTanX or math.abs(LocalY) - Radius > ForwardZ * ViewTanY then return true end
	if HasOccluder and ForwardZ - Radius > OccFarZ then
		const InvZ = 1 / math.max(NEAR_CLIP, ForwardZ) :: number
		const ProjRadius = Radius * InvZ :: number
		const ProjX, ProjY = LocalX * InvZ, LocalY * InvZ
		if ProjX - ProjRadius >= OccMinX and ProjX + ProjRadius <= OccMaxX and ProjY - ProjRadius >= OccMinY and ProjY + ProjRadius <= OccMaxY then return true end
	end
	return false
end

-- ============================================================================
-- 2. FRONT-TO-BACK CULL PREPARATION & PACKING
-- ============================================================================

--[=[
	Filters, subdivides, and sorts visible entities front-to-back without copying into `Obj.Packed`.
	@param Obj EntityBvh.EntityBvh -- Source EntityBvh with populated `Visible` buffer.
	@param Storage EcsTypes.EcsStorageTable -- Source ECS storage buffers.
	@param RawVisibleCount number -- Number of raw visible candidates in `Obj.Visible`.
	@param Cam CameraQuery -- Active camera frustum descriptor.
	@return (buffer, number, ViewCullingHelper.SubScratch, buffer) -- `(SortedIds, FilteredCount, SubScratch, SortedDepths)`.
]=]
function ViewCulling.PrepareFrontToBack(
	Obj: EntityBvh.EntityBvh, Storage: EcsTypes.EcsStorageTable, RawVisibleCount: number, Cam: CameraQuery
): (buffer, number, ViewCullingHelper.SubScratch, buffer)
	SubScratch.SubCount = 0
	if RawVisibleCount <= 0 then return SortedIds, 0, SubScratch, SortedDepths end
	EnsureScratchCapacity(math.max(RawVisibleCount * 2 + 128, 256))

	const Visible, SrcPos, SrcSize, SrcDir, SrcSet = Obj.Visible, Storage.Position, Storage.Size, Storage.Direction, Storage.Settings
	const CamPos, CamRight, CamUp, CamLook = Cam.Pos, Cam.Right, Cam.Up, Cam.Look
	local BestOccRadius, ActiveOcc = OCCLUDER_MIN_PROJ_RADIUS, false
	local LocalOccFarZ, LocalOccMinX, LocalOccMaxX, LocalOccMinY, LocalOccMaxY = 0, 0, 0, 0, 0
	local PrevDepth, NeedsSort, SumAxes, MaxPlaneAxis, MaxCubeAxis = -math.huge, false, 0, 0, 0

	for K = 0, RawVisibleCount - 1 do
		const Off4 = K * 4 :: number
		const ZeroIdx = buffer.readu32(Visible, Off4) :: number
		const CompOff = ZeroIdx * COMPONENT_STRIDE :: number
		const Rel = vector.create(buffer.readf32(SrcPos, CompOff) - CamPos.x, buffer.readf32(SrcPos, CompOff + 4) - CamPos.y, buffer.readf32(SrcPos, CompOff + 8) - CamPos.z)
		const SX, SY, SZ = buffer.readf32(SrcSize, CompOff), buffer.readf32(SrcSize, CompOff + 4), buffer.readf32(SrcSize, CompOff + 8)
		const ForwardZ, Radius = vector.dot(Rel, CamLook), (SX + SY + SZ) * RADIUS_PADDING_FACTOR
		const FrontDepth = ForwardZ - Radius :: number

		buffer.writeu32(SortedIds, Off4, ZeroIdx)
		buffer.writef32(SortedDepths, Off4, FrontDepth)
		buffer.writef32(CandForwardZ, Off4, ForwardZ)
		buffer.writef32(CandRadii, Off4, Radius)
		if FrontDepth < PrevDepth then NeedsSort = true end
		PrevDepth = FrontDepth

		const ASX, ASY, ASZ = math.abs(SX), math.abs(SY), math.abs(SZ)
		SumAxes += ASX + ASY + ASZ
		const ShapeId = bit32.band(bit32.rshift(buffer.readu32(SrcSet, ZeroIdx * SETTINGS_STRIDE), SHAPE_ID_SHIFT), MAX_SHAPE_ID) :: number
		const MaxAxis = math.max(ASX, ASY, ASZ) :: number
		if ShapeId == SHAPE_PLANE and MaxAxis > MaxPlaneAxis then MaxPlaneAxis = MaxAxis
		elseif ShapeId == SHAPE_CUBE and MaxAxis > MaxCubeAxis then MaxCubeAxis = MaxAxis end

		if ForwardZ <= NEAR_CLIP or ForwardZ > FAR_CLIP then continue end
		const ScaledMin = math.min(SX, SY, SZ) * OCCLUDER_INSCRIBED_FACTOR :: number
		if ScaledMin > BestOccRadius * ForwardZ then
			const InvZ = 1 / ForwardZ :: number
			const InsR = ScaledMin * InvZ :: number
			const PX, PY = vector.dot(Rel, CamRight) * InvZ, vector.dot(Rel, CamUp) * InvZ
			BestOccRadius, ActiveOcc, LocalOccFarZ = InsR, true, ForwardZ + Radius
			LocalOccMinX, LocalOccMaxX, LocalOccMinY, LocalOccMaxY = PX - InsR, PX + InsR, PY - InsR, PY + InsR
		end
	end

	local FilteredCount = RawVisibleCount :: number
	if ActiveOcc then
		FilteredCount, PrevDepth, NeedsSort, SumAxes, MaxPlaneAxis, MaxCubeAxis = 0, -math.huge, false, 0, 0, 0
		for K = 0, RawVisibleCount - 1 do
			const Off4 = K * 4 :: number
			const ZeroIdx, FrontDepth = buffer.readu32(SortedIds, Off4), buffer.readf32(SortedDepths, Off4)
			const CompOff = ZeroIdx * COMPONENT_STRIDE :: number
			if FrontDepth > LocalOccFarZ then
				const Rel = vector.create(buffer.readf32(SrcPos, CompOff) - CamPos.x, buffer.readf32(SrcPos, CompOff + 4) - CamPos.y, buffer.readf32(SrcPos, CompOff + 8) - CamPos.z)
				const InvZ = 1 / math.max(NEAR_CLIP, buffer.readf32(CandForwardZ, Off4)) :: number
				const ProjR = buffer.readf32(CandRadii, Off4) * InvZ :: number
				const PX, PY = vector.dot(Rel, CamRight) * InvZ, vector.dot(Rel, CamUp) * InvZ
				if PX - ProjR >= LocalOccMinX and PX + ProjR <= LocalOccMaxX and PY - ProjR >= LocalOccMinY and PY + ProjR <= LocalOccMaxY then continue end
			end

			if FrontDepth < PrevDepth then NeedsSort = true end
			PrevDepth = FrontDepth
			const ASX, ASY, ASZ = math.abs(buffer.readf32(SrcSize, CompOff)), math.abs(buffer.readf32(SrcSize, CompOff + 4)), math.abs(buffer.readf32(SrcSize, CompOff + 8))
			SumAxes += ASX + ASY + ASZ
			const ShapeId = bit32.band(bit32.rshift(buffer.readu32(SrcSet, ZeroIdx * SETTINGS_STRIDE), SHAPE_ID_SHIFT), MAX_SHAPE_ID) :: number
			const MaxAxis = math.max(ASX, ASY, ASZ) :: number
			if ShapeId == SHAPE_PLANE and MaxAxis > MaxPlaneAxis then MaxPlaneAxis = MaxAxis
			elseif ShapeId == SHAPE_CUBE and MaxAxis > MaxCubeAxis then MaxCubeAxis = MaxAxis end

			const WOff = FilteredCount * 4 :: number
			buffer.writeu32(SortedIds, WOff, ZeroIdx); buffer.writef32(SortedDepths, WOff, FrontDepth)
			FilteredCount += 1
		end
	end

	FilteredCount, NeedsSort = ViewCullingHelper.ExpandMassiveCandidates(
		SortedIds, SortedDepths, FilteredCount, NeedsSort, ScratchCap, SubScratch,
		SrcPos, SrcSize, SrcDir, SrcSet, CamPos, CamRight, CamUp, CamLook, Cam.GuardBandX, Cam.GuardBandY,
		SumAxes, MaxPlaneAxis, MaxCubeAxis
	)
	if NeedsSort and FilteredCount > 1 then
		ViewCullingHelper.SortAscendingByDepth(SortedDepths, SortedIds, FilteredCount, SortStack)
	end
	return SortedIds, FilteredCount, SubScratch, SortedDepths
end

--[=[
	Packs `Obj.Visible` into `Obj.Packed` sorted front-to-back along `Cam.Look`.
	@param Obj EntityBvh.EntityBvh -- Source EntityBvh with populated `Visible` buffer.
	@param Storage EcsTypes.EcsStorageTable -- Source ECS storage buffers.
	@param RawVisibleCount number -- Number of raw visible candidates in `Obj.Visible`.
	@param Cam CameraQuery -- Active camera frustum descriptor.
	@return (EntityBvh.PackedStorage, number) -- `(PackedStorage, FilteredCount)`.
]=]
function ViewCulling.PackFrontToBack(
	Obj: EntityBvh.EntityBvh, Storage: EcsTypes.EcsStorageTable, RawVisibleCount: number, Cam: CameraQuery
): (EntityBvh.PackedStorage, number)
	if RawVisibleCount <= 0 then return Obj.Packed, 0 end
	const Ids, FilteredCount, Sub = ViewCulling.PrepareFrontToBack(Obj, Storage, RawVisibleCount, Cam)
	const Out = EntityBvh.EnsurePackedCapacity(Obj, math.max(1, FilteredCount))
	ViewCullingHelper.PackSortedIntoBuffers(Ids, FilteredCount, Sub, Storage, Out)
	return Out, FilteredCount
end

--[=[
	Reloads tunable culling parameters from `RenderConfig`.
]=]
function ViewCulling.Reconfigure()
	PADDING_AMOUNT = RenderConfig.CullingPaddingAmount :: number
	BASE_TAN_Y = math.tan(math.rad(RenderConfig.CullingReferenceFOV :: number) * 0.5) * PADDING_AMOUNT
	BASE_TAN_X, BASE_BACK_PADDING = BASE_TAN_Y * ASPECT_RATIO, RenderConfig.CullingBaseBackPadding * PADDING_AMOUNT
	RADIUS_PADDING_FACTOR = RenderConfig.CullingRadiusPaddingFactor * PADDING_AMOUNT
	NEAR_CLIP, FAR_CLIP = RenderConfig.CullingNearClip :: number, RenderConfig.CullingFarClip :: number
	OCCLUDER_INSCRIBED_FACTOR = RenderConfig.OccluderInscribedRadiusFactor :: number
	OCCLUDER_MIN_PROJ_RADIUS = RenderConfig.OccluderMinProjectedRadius :: number
	CULLING_REFERENCE_FOV = RenderConfig.CullingReferenceFOV :: number
	ViewTanX, ViewTanY = BASE_TAN_X, BASE_TAN_Y
	const SortStackBytes = RenderConfig.CleanerSortStackDepth * 8 :: number
	if SortStackBytes ~= SORT_STACK_BYTES then
		SORT_STACK_BYTES, SortStack = SortStackBytes, buffer.create(SortStackBytes)
	end
	ViewCullingHelper.Reconfigure()
end

return ViewCulling
