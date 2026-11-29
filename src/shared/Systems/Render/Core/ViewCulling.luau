--!strict
--!native
--!optimize 2

--[=[
	@class ViewCulling
	Dominant-occluder prepass, front-to-back render packing with oversized Plane/Cube
	virtual subdivision, and frustum observer culling for server delta replication.
]=]

const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const ConfigsFolder = SharedFolder:WaitForChild("Configs")
const RenderConfig = require(ConfigsFolder:WaitForChild("RenderConfig"))
const CameraConfig = require(game:GetService("ReplicatedStorage"):WaitForChild("SharedGameplay"):WaitForChild("Configs"):WaitForChild("CameraConfig"))
const EcsConfigs = require(ConfigsFolder:WaitForChild("EcsConfigs"))
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const SettingsComponent = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Ecs"))
const EntityBvh = require(script.Parent:WaitForChild("EntityBvh"))
const ViewCullingHelper = require(script.Parent:WaitForChild("ViewCullingHelper"))

local PADDING_AMOUNT = RenderConfig.CullingPaddingAmount :: number
const ASPECT_RATIO = (RenderConfig.RenderWidth / RenderConfig.RenderHeight) :: number
local BASE_TAN_Y = math.tan(math.rad(RenderConfig.CullingReferenceFOV :: number) * 0.5) * PADDING_AMOUNT :: number
local BASE_TAN_X = BASE_TAN_Y * ASPECT_RATIO :: number
local BASE_BACK_PADDING = RenderConfig.CullingBaseBackPadding * PADDING_AMOUNT :: number
local RADIUS_PADDING_FACTOR = RenderConfig.CullingRadiusPaddingFactor * PADDING_AMOUNT :: number
local NEAR_CLIP = RenderConfig.CullingNearClip :: number
local FAR_CLIP = RenderConfig.CullingFarClip :: number
local OCCLUDER_INSCRIBED_FACTOR = RenderConfig.OccluderInscribedRadiusFactor :: number
local OCCLUDER_MIN_PROJ_RADIUS = RenderConfig.OccluderMinProjectedRadius :: number
local CULLING_REFERENCE_FOV = RenderConfig.CullingReferenceFOV :: number
local SORT_STACK_BYTES = RenderConfig.CleanerSortStackDepth * 8 :: number

const COMPONENT_STRIDE = EcsConfigs.PositionStride :: number
const DIRECTION_STRIDE = EcsConfigs.DirectionStride :: number
const VISUAL_STRIDE = EcsConfigs.VisualStride :: number
const SETTINGS_STRIDE = EcsConfigs.SettingsStride :: number
const RENDER_MASK = SettingsComponent.RenderMask :: number
const VIRTUAL_SUB_BIT = ViewCullingHelper.VirtualSubBit :: number
const SUB_INDEX_MASK = ViewCullingHelper.SubIndexMask :: number

local ViewOriginX, ViewOriginY, ViewOriginZ = 0 :: number, 0 :: number, 0 :: number
local ViewRightX, ViewRightY, ViewRightZ = 1 :: number, 0 :: number, 0 :: number
local ViewUpX, ViewUpY, ViewUpZ = 0 :: number, 1 :: number, 0 :: number
local ViewLookX, ViewLookY, ViewLookZ = 0 :: number, 0 :: number, -1 :: number
local ViewTanX, ViewTanY = BASE_TAN_X, BASE_TAN_Y
local HasOccluder = false :: boolean
local OccFarZ, OccMinX, OccMaxX, OccMinY, OccMaxY = 0, 0, 0, 0, 0

local ScratchCap = 0 :: number
local SortedIds = buffer.create(0) :: buffer
local SortedDepths = buffer.create(0) :: buffer
local SortStack = buffer.create(SORT_STACK_BYTES) :: buffer
local SubScratch: ViewCullingHelper.SubScratch = {
	Capacity = 0,
	SubPositions = buffer.create(0),
	SubSizes = buffer.create(0),
	SubParentIdxs = buffer.create(0),
	MassiveIdxs = buffer.create(0),
	MassiveDepths = buffer.create(0),
}

local function ensureScratchCapacity(Needed: number)
	if Needed <= ScratchCap then return end
	const NextCap = math.max(64, Needed * 2) :: number
	ScratchCap = NextCap
	SortedIds = buffer.create(NextCap * 4)
	SortedDepths = buffer.create(NextCap * 4)
	SubScratch = {
		Capacity = NextCap,
		SubPositions = buffer.create(NextCap * COMPONENT_STRIDE),
		SubSizes = buffer.create(NextCap * COMPONENT_STRIDE),
		SubParentIdxs = buffer.create(NextCap * 4),
		MassiveIdxs = buffer.create(NextCap * 4),
		MassiveDepths = buffer.create(NextCap * 4),
	}
end

local ViewCulling = {
	SortAscendingByDepth = ViewCullingHelper.SortAscendingByDepth,
}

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
	ViewOriginX = OriginX - LookX * TotalBackPadding
	ViewOriginY = OriginY - LookY * TotalBackPadding
	ViewOriginZ = OriginZ - LookZ * TotalBackPadding
	ViewRightX, ViewRightY, ViewRightZ = RightX, RightY, RightZ
	ViewUpX, ViewUpY, ViewUpZ = UpX, UpY, UpZ
	ViewLookX, ViewLookY, ViewLookZ = LookX, LookY, LookZ
	HasOccluder = false
end

function ViewCulling.PrepassDominantOccluder(EntityCount: number, Positions: buffer, Sizes: buffer, Settings: buffer)
	HasOccluder = false
	local BestInscribedRadius = OCCLUDER_MIN_PROJ_RADIUS :: number
	for EntityIndex = 1, EntityCount do
		if bit32.band(buffer.readu32(Settings, (EntityIndex - 1) * SETTINGS_STRIDE), RENDER_MASK) ~= RENDER_MASK then
			continue
		end
		const Offset = (EntityIndex - 1) * COMPONENT_STRIDE :: number
		const RelX = buffer.readf32(Positions, Offset) - ViewOriginX :: number
		const RelY = buffer.readf32(Positions, Offset + 4) - ViewOriginY :: number
		const RelZ = buffer.readf32(Positions, Offset + 8) - ViewOriginZ :: number
		const ForwardZ = RelX * ViewLookX + RelY * ViewLookY + RelZ * ViewLookZ :: number
		if ForwardZ <= NEAR_CLIP or ForwardZ > FAR_CLIP then continue end

		const SizeX, SizeY, SizeZ = buffer.readf32(Sizes, Offset), buffer.readf32(Sizes, Offset + 4), buffer.readf32(Sizes, Offset + 8)
		const ScaledMinAxis = math.min(SizeX, SizeY, SizeZ) * OCCLUDER_INSCRIBED_FACTOR :: number
		if ScaledMinAxis > BestInscribedRadius * ForwardZ then
			const InvZ = 1 / ForwardZ :: number
			const InscribedRadius = ScaledMinAxis * InvZ :: number
			const Radius = (SizeX + SizeY + SizeZ) * RADIUS_PADDING_FACTOR :: number
			const ProjX = (RelX * ViewRightX + RelY * ViewRightY + RelZ * ViewRightZ) * InvZ :: number
			const ProjY = (RelX * ViewUpX + RelY * ViewUpY + RelZ * ViewUpZ) * InvZ :: number
			BestInscribedRadius = InscribedRadius
			HasOccluder = true
			OccFarZ = ForwardZ + Radius
			OccMinX, OccMaxX = ProjX - InscribedRadius, ProjX + InscribedRadius
			OccMinY, OccMaxY = ProjY - InscribedRadius, ProjY + InscribedRadius
		end
	end
end

function ViewCulling.IsEntityCulled(EntityIndex: number, Positions: buffer, Sizes: buffer): boolean
	const Offset = (EntityIndex - 1) * COMPONENT_STRIDE :: number
	if Offset < 0 or Offset + COMPONENT_STRIDE > buffer.len(Positions) or Offset + COMPONENT_STRIDE > buffer.len(Sizes) then
		return true
	end
	const RelX = buffer.readf32(Positions, Offset) - ViewOriginX :: number
	const RelY = buffer.readf32(Positions, Offset + 4) - ViewOriginY :: number
	const RelZ = buffer.readf32(Positions, Offset + 8) - ViewOriginZ :: number
	const SizeX, SizeY, SizeZ = buffer.readf32(Sizes, Offset), buffer.readf32(Sizes, Offset + 4), buffer.readf32(Sizes, Offset + 8)

	const Radius = (SizeX + SizeY + SizeZ) * RADIUS_PADDING_FACTOR :: number
	const ForwardZ = RelX * ViewLookX + RelY * ViewLookY + RelZ * ViewLookZ :: number
	if ForwardZ + Radius < NEAR_CLIP or ForwardZ - Radius > FAR_CLIP then return true end

	const LocalX = RelX * ViewRightX + RelY * ViewRightY + RelZ * ViewRightZ :: number
	const LocalY = RelX * ViewUpX + RelY * ViewUpY + RelZ * ViewUpZ :: number
	if math.abs(LocalX) - Radius > ForwardZ * ViewTanX or math.abs(LocalY) - Radius > ForwardZ * ViewTanY then
		return true
	end

	if HasOccluder and ForwardZ - Radius > OccFarZ then
		const InvZ = 1 / math.max(NEAR_CLIP, ForwardZ) :: number
		const ProjRadius = Radius * InvZ :: number
		const ProjX, ProjY = LocalX * InvZ, LocalY * InvZ
		if ProjX - ProjRadius >= OccMinX and ProjX + ProjRadius <= OccMaxX and ProjY - ProjRadius >= OccMinY and ProjY + ProjRadius <= OccMaxY then
			return true
		end
	end
	return false
end

--[=[
	Packs `CullBvh.Visible` (0-based indices) into `CullBvh.Packed` sorted
	front-to-back, applying dominant-occluder rejection and Plane/Cube subdivision
	while leaving `CullBvh.Visible` intact for `Shadows.Stage`.
]=]
function ViewCulling.PackFrontToBack(
	Obj: EntityBvh.EntityBvh,
	Storage: EcsTypes.EcsStorageTable,
	RawVisibleCount: number,
	Cam: { Pos: vector, Right: vector, Up: vector, Look: vector, GuardBandX: number, GuardBandY: number }
): (EntityBvh.PackedStorage, number)
	if RawVisibleCount <= 0 then
		return Obj.Packed, 0
	end

	const MaxExpanded = math.max(RawVisibleCount * 4, 256) :: number
	ensureScratchCapacity(MaxExpanded)

	const Visible = Obj.Visible
	const SrcPos, SrcSize, SrcDir = Storage.Position, Storage.Size, Storage.Direction
	const SrcVis, SrcSet = Storage.Visual, Storage.Settings
	const CamPos, CamRight, CamUp, CamLook = Cam.Pos, Cam.Right, Cam.Up, Cam.Look

	local BestOccRadius = OCCLUDER_MIN_PROJ_RADIUS :: number
	local ActiveOcc = false :: boolean
	local LocalOccFarZ, LocalOccMinX, LocalOccMaxX, LocalOccMinY, LocalOccMaxY = 0, 0, 0, 0, 0

	for K = 0, RawVisibleCount - 1 do
		const ZeroIdx = buffer.readu32(Visible, K * 4) :: number
		const CompOff = ZeroIdx * COMPONENT_STRIDE :: number
		const Rel = vector.create(
			buffer.readf32(SrcPos, CompOff) - CamPos.x,
			buffer.readf32(SrcPos, CompOff + 4) - CamPos.y,
			buffer.readf32(SrcPos, CompOff + 8) - CamPos.z
		)
		const ForwardZ = vector.dot(Rel, CamLook) :: number
		if ForwardZ <= NEAR_CLIP or ForwardZ > FAR_CLIP then continue end
		const SX, SY, SZ = buffer.readf32(SrcSize, CompOff), buffer.readf32(SrcSize, CompOff + 4), buffer.readf32(SrcSize, CompOff + 8)
		const ScaledMin = math.min(SX, SY, SZ) * OCCLUDER_INSCRIBED_FACTOR :: number
		if ScaledMin > BestOccRadius * ForwardZ then
			const InvZ = 1 / ForwardZ :: number
			const InsR = ScaledMin * InvZ :: number
			const Rad = (SX + SY + SZ) * RADIUS_PADDING_FACTOR :: number
			const PX, PY = vector.dot(Rel, CamRight) * InvZ, vector.dot(Rel, CamUp) * InvZ
			BestOccRadius, ActiveOcc, LocalOccFarZ = InsR, true, ForwardZ + Rad
			LocalOccMinX, LocalOccMaxX, LocalOccMinY, LocalOccMaxY = PX - InsR, PX + InsR, PY - InsR, PY + InsR
		end
	end

	local FilteredCount = 0 :: number
	local PrevDepth = -math.huge :: number
	local NeedsSort = false :: boolean

	for K = 0, RawVisibleCount - 1 do
		const ZeroIdx = buffer.readu32(Visible, K * 4) :: number
		const CompOff = ZeroIdx * COMPONENT_STRIDE :: number
		const Rel = vector.create(
			buffer.readf32(SrcPos, CompOff) - CamPos.x,
			buffer.readf32(SrcPos, CompOff + 4) - CamPos.y,
			buffer.readf32(SrcPos, CompOff + 8) - CamPos.z
		)
		const SX, SY, SZ = buffer.readf32(SrcSize, CompOff), buffer.readf32(SrcSize, CompOff + 4), buffer.readf32(SrcSize, CompOff + 8)
		const Radius = (SX + SY + SZ) * RADIUS_PADDING_FACTOR :: number
		const ForwardZ = vector.dot(Rel, CamLook) :: number
		const FrontDepth = ForwardZ - Radius :: number

		if ActiveOcc and FrontDepth > LocalOccFarZ then
			const InvZ = 1 / math.max(NEAR_CLIP, ForwardZ) :: number
			const ProjR = Radius * InvZ :: number
			const PX, PY = vector.dot(Rel, CamRight) * InvZ, vector.dot(Rel, CamUp) * InvZ
			if PX - ProjR >= LocalOccMinX and PX + ProjR <= LocalOccMaxX and PY - ProjR >= LocalOccMinY and PY + ProjR <= LocalOccMaxY then
				continue
			end
		end

		if FrontDepth < PrevDepth then NeedsSort = true end
		PrevDepth = FrontDepth
		const WOff = FilteredCount * 4 :: number
		buffer.writeu32(SortedIds, WOff, ZeroIdx)
		buffer.writef32(SortedDepths, WOff, FrontDepth)
		FilteredCount += 1
	end

	FilteredCount, NeedsSort = ViewCullingHelper.ExpandMassiveCandidates(
		SortedIds, SortedDepths, FilteredCount, NeedsSort, ScratchCap, SubScratch,
		SrcPos, SrcSize, SrcDir, SrcSet,
		CamPos, CamRight, CamUp, CamLook, Cam.GuardBandX, Cam.GuardBandY
	)

	if NeedsSort and FilteredCount > 1 then
		ViewCullingHelper.SortAscendingByDepth(SortedDepths, SortedIds, FilteredCount, SortStack)
	end

	const Out = EntityBvh.EnsurePackedCapacity(Obj, math.max(1, FilteredCount))
	const SubPos, SubSize, SubParents = SubScratch.SubPositions, SubScratch.SubSizes, SubScratch.SubParentIdxs

	for Slot = 0, FilteredCount - 1 do
		const Key = buffer.readu32(SortedIds, Slot * 4) :: number
		const DstComp = Slot * COMPONENT_STRIDE :: number
		if bit32.btest(Key, VIRTUAL_SUB_BIT) then
			const SubIdx = bit32.band(Key, SUB_INDEX_MASK) - 1 :: number
			const ParentIdx = buffer.readu32(SubParents, SubIdx * 4) :: number
			const SubCompOff = SubIdx * COMPONENT_STRIDE :: number
			buffer.copy(Out.Position, DstComp, SubPos, SubCompOff, COMPONENT_STRIDE)
			buffer.copy(Out.Size, DstComp, SubSize, SubCompOff, COMPONENT_STRIDE)
			buffer.copy(Out.Direction, Slot * DIRECTION_STRIDE, SrcDir, ParentIdx * DIRECTION_STRIDE, DIRECTION_STRIDE)
			buffer.writeu32(Out.Visual, Slot * VISUAL_STRIDE, buffer.readu32(SrcVis, ParentIdx * VISUAL_STRIDE))
			buffer.writeu32(Out.Settings, Slot * SETTINGS_STRIDE, buffer.readu32(SrcSet, ParentIdx * SETTINGS_STRIDE))
		else
			const SrcComp = Key * COMPONENT_STRIDE :: number
			buffer.copy(Out.Position, DstComp, SrcPos, SrcComp, COMPONENT_STRIDE)
			buffer.copy(Out.Size, DstComp, SrcSize, SrcComp, COMPONENT_STRIDE)
			buffer.copy(Out.Direction, Slot * DIRECTION_STRIDE, SrcDir, Key * DIRECTION_STRIDE, DIRECTION_STRIDE)
			buffer.writeu32(Out.Visual, Slot * VISUAL_STRIDE, buffer.readu32(SrcVis, Key * VISUAL_STRIDE))
			buffer.writeu32(Out.Settings, Slot * SETTINGS_STRIDE, buffer.readu32(SrcSet, Key * SETTINGS_STRIDE))
		end
	end

	return Out, FilteredCount
end

--[=[
	Re-reads the culling, occluder and sort tunables from `RenderConfig` (and its sub-helper) so
	changes made through the `Render` facade take effect on the next frame.
]=]
function ViewCulling.Reconfigure()
	PADDING_AMOUNT = RenderConfig.CullingPaddingAmount :: number
	BASE_TAN_Y = math.tan(math.rad(RenderConfig.CullingReferenceFOV :: number) * 0.5) * PADDING_AMOUNT
	BASE_TAN_X = BASE_TAN_Y * ASPECT_RATIO
	BASE_BACK_PADDING = RenderConfig.CullingBaseBackPadding * PADDING_AMOUNT
	RADIUS_PADDING_FACTOR = RenderConfig.CullingRadiusPaddingFactor * PADDING_AMOUNT
	NEAR_CLIP = RenderConfig.CullingNearClip :: number
	FAR_CLIP = RenderConfig.CullingFarClip :: number
	OCCLUDER_INSCRIBED_FACTOR = RenderConfig.OccluderInscribedRadiusFactor :: number
	OCCLUDER_MIN_PROJ_RADIUS = RenderConfig.OccluderMinProjectedRadius :: number
	CULLING_REFERENCE_FOV = RenderConfig.CullingReferenceFOV :: number
	ViewTanX, ViewTanY = BASE_TAN_X, BASE_TAN_Y

	const SortStackBytes = RenderConfig.CleanerSortStackDepth * 8 :: number
	if SortStackBytes ~= SORT_STACK_BYTES then
		SORT_STACK_BYTES = SortStackBytes
		SortStack = buffer.create(SortStackBytes)
	end
	ViewCullingHelper.Reconfigure()
end

return ViewCulling
