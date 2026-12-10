--!strict
--!optimize 2

--[=[
	@class ViewCullingHelper
	Virtual subdivision of oversized cube/plane entities and packed buffer
	copy helpers for front-to-back frustum culling.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const ConfigsFolder = SharedFolder:WaitForChild("Configs")

-- Libraries --
const RenderConfig = require(ConfigsFolder:WaitForChild("RenderConfig"))
const EcsConfigs = require(ConfigsFolder:WaitForChild("EcsConfigs"))
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const SettingsComponent = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Ecs"))
const EntityBvh = require(script.Parent:WaitForChild("EntityBvh"))
const ViewSortHelper = require(script.Parent:WaitForChild("ViewSortHelper"))

-- Configs --
const COMPONENT_STRIDE = EcsConfigs.PositionStride :: number
const DIRECTION_STRIDE = EcsConfigs.DirectionStride :: number
const VISUAL_STRIDE = EcsConfigs.VisualStride :: number
const SETTINGS_STRIDE = EcsConfigs.SettingsStride :: number
const SHAPE_ID_SHIFT = SettingsComponent.ShapeIdBitOffset :: number
const MAX_SHAPE_ID = SettingsComponent.MaxShapeId :: number
const IS_AABB_MASK = SettingsComponent.IsAabbMask :: number
local RADIUS_PADDING_FACTOR = RenderConfig.CullingRadiusPaddingFactor * RenderConfig.CullingPaddingAmount :: number
const NEAR_CLIP, FAR_CLIP = RenderConfig.RenderNearClip :: number, RenderConfig.RenderFarClip :: number
const VIRTUAL_SUB_BIT, SUB_INDEX_MASK = 0x80000000 :: number, 0x7FFFFFFF :: number
local PLANE_MAX_AXIS_SPLITS = RenderConfig.SubdividePlaneMaxAxisSplits :: number
local PLANE_TRIGGER_MULT = RenderConfig.SubdividePlaneTriggerMultiplier :: number
local CUBE_MAX_AXIS_SPLITS = RenderConfig.SubdivideCubeMaxAxisSplits :: number
local CUBE_TRIGGER_MULT = RenderConfig.SubdivideCubeTriggerMultiplier :: number
local AXIS_SPLIT_MULT = RenderConfig.SubdivideAxisMinMultiplier :: number
const SHAPE_CUBE, SHAPE_PLANE = 0 :: number, 4 :: number

export type SubScratch = {
	Capacity: number, SubCount: number, SubPositions: buffer, SubSizes: buffer, SubParentIdxs: buffer, MassiveIdxs: buffer, MassiveDepths: buffer,
}

-- Tables --
local ViewCullingHelper = {
	VirtualSubBit = VIRTUAL_SUB_BIT,
	SubIndexMask = SUB_INDEX_MASK,
	SortAscendingByDepth = ViewSortHelper.SortAscendingByDepth,
}

-- Functions --
-- ============================================================================
-- 1. VIRTUAL SUBDIVISION & PACKING HELPERS
-- ============================================================================

--[=[
	Subdivides oversized cube/plane entities into frustum-culled virtual sub-cells.
	@param SortedIds buffer -- Candidate `u32` entity key buffer.
	@param SortedDepths buffer -- Candidate `f32` front-depth buffer.
	@param BaseVisibleCount number -- Input visible candidate count.
	@param BaseNeedsSort boolean -- Whether input depths are currently unsorted.
	@param MaxOutEntries number -- Maximum entries allowed in `SortedIds`.
	@param Sub SubScratch -- Preallocated virtual subdivision scratch buffers.
	@param Positions buffer -- Entity position buffer.
	@param Sizes buffer -- Entity size buffer.
	@param Directions buffer -- Entity orientation basis buffer.
	@param Settings buffer -- Entity settings bitfield buffer.
	@param CamPos vector -- Camera world position.
	@param CamRight vector -- Camera right axis.
	@param CamUp vector -- Camera up axis.
	@param CamLook vector -- Camera forward axis.
	@param GuardX number -- Horizontal frustum guard-band tangent.
	@param GuardY number -- Vertical frustum guard-band tangent.
	@param PreSumAxes number? -- Optional precomputed sum of visible axis sizes.
	@param PreMaxPlaneAxis number? -- Optional precomputed max plane extent.
	@param PreMaxCubeAxis number? -- Optional precomputed max cube extent.
	@return (number, boolean) -- `(NewVisibleCount, NeedsSort)`.
]=]
function ViewCullingHelper.ExpandMassiveCandidates(
	SortedIds: buffer, SortedDepths: buffer, BaseVisibleCount: number, BaseNeedsSort: boolean,
	MaxOutEntries: number, Sub: SubScratch,
	Positions: buffer, Sizes: buffer, Directions: buffer, Settings: buffer,
	CamPos: vector, CamRight: vector, CamUp: vector, CamLook: vector, GuardX: number, GuardY: number,
	PreSumAxes: number?, PreMaxPlaneAxis: number?, PreMaxCubeAxis: number?
): (number, boolean)
	Sub.SubCount = 0
	if BaseVisibleCount <= 0 then return 0, BaseNeedsSort end
	local SumAxes, MaxPlaneAxis, MaxCubeAxis = PreSumAxes or 0, PreMaxPlaneAxis or 0, PreMaxCubeAxis or 0
	if PreSumAxes == nil then
		for i = 0, BaseVisibleCount - 1 do
			const ZeroIdx = buffer.readu32(SortedIds, i * 4) :: number
			const CompOff = ZeroIdx * COMPONENT_STRIDE :: number
			const SX, SY, SZ = math.abs(buffer.readf32(Sizes, CompOff)), math.abs(buffer.readf32(Sizes, CompOff + 4)), math.abs(buffer.readf32(Sizes, CompOff + 8))
			SumAxes += SX + SY + SZ
			const ShapeId = bit32.band(bit32.rshift(buffer.readu32(Settings, ZeroIdx * SETTINGS_STRIDE), SHAPE_ID_SHIFT), MAX_SHAPE_ID) :: number
			const M = math.max(SX, SY, SZ) :: number
			if ShapeId == SHAPE_PLANE and M > MaxPlaneAxis then MaxPlaneAxis = M
			elseif ShapeId == SHAPE_CUBE and M > MaxCubeAxis then MaxCubeAxis = M end
		end
	end

	const MeanSize = math.max(1, SumAxes / (BaseVisibleCount * 3)) :: number
	const PlaneTrigger, CubeTrigger = MeanSize * PLANE_TRIGGER_MULT, MeanSize * CUBE_TRIGGER_MULT
	if MaxPlaneAxis <= PlaneTrigger and MaxCubeAxis <= CubeTrigger then return BaseVisibleCount, BaseNeedsSort end

	const AxisSplitMin, InvMeanSize = MeanSize * AXIS_SPLIT_MULT, 1 / MeanSize
	if Sub.Capacity < MaxOutEntries then
		const NextSubCap = math.max(256, MaxOutEntries) :: number
		Sub.Capacity = NextSubCap
		Sub.SubPositions = buffer.create(NextSubCap * COMPONENT_STRIDE)
		Sub.SubSizes = buffer.create(NextSubCap * COMPONENT_STRIDE)
		Sub.SubParentIdxs = buffer.create(NextSubCap * 4)
		Sub.MassiveIdxs = buffer.create(NextSubCap * 4)
		Sub.MassiveDepths = buffer.create(NextSubCap * 4)
	end
	const MassiveIdxs, MassiveDepths = Sub.MassiveIdxs, Sub.MassiveDepths
	local KeptCount, MassiveCount = 0, 0
	for i = 0, BaseVisibleCount - 1 do
		const ReadOff = i * 4 :: number
		const ZeroIdx, Depth = buffer.readu32(SortedIds, ReadOff), buffer.readf32(SortedDepths, ReadOff)
		const ShapeId = bit32.band(bit32.rshift(buffer.readu32(Settings, ZeroIdx * SETTINGS_STRIDE), SHAPE_ID_SHIFT), MAX_SHAPE_ID) :: number
		const CompOff = ZeroIdx * COMPONENT_STRIDE :: number
		const MaxAxis = math.max(math.abs(buffer.readf32(Sizes, CompOff)), math.abs(buffer.readf32(Sizes, CompOff + 4)), math.abs(buffer.readf32(Sizes, CompOff + 8))) :: number
		if (ShapeId == SHAPE_PLANE and MaxAxis > PlaneTrigger) or (ShapeId == SHAPE_CUBE and MaxAxis > CubeTrigger) then
			const MOff = MassiveCount * 4 :: number
			buffer.writeu32(MassiveIdxs, MOff, ZeroIdx); buffer.writef32(MassiveDepths, MOff, Depth)
			MassiveCount += 1
		else
			const WOff = KeptCount * 4 :: number
			buffer.writeu32(SortedIds, WOff, ZeroIdx); buffer.writef32(SortedDepths, WOff, Depth)
			KeptCount += 1
		end
	end
	if MassiveCount == 0 then return BaseVisibleCount, BaseNeedsSort end

	const SubPositions, SubSizes, SubParentIdxs, MaxSubParts = Sub.SubPositions, Sub.SubSizes, Sub.SubParentIdxs, Sub.Capacity
	local OutCount, SubCount = KeptCount, 0
	for m = 0, MassiveCount - 1 do
		const MOff = m * 4 :: number
		const ZeroIdx, OrigDepth = buffer.readu32(MassiveIdxs, MOff), buffer.readf32(MassiveDepths, MOff)
		const PropReg = buffer.readu32(Settings, ZeroIdx * SETTINGS_STRIDE) :: number
		const ShapeId = bit32.band(bit32.rshift(PropReg, SHAPE_ID_SHIFT), MAX_SHAPE_ID) :: number
		const CompOff = ZeroIdx * COMPONENT_STRIDE :: number
		const SizeX, SizeY, SizeZ = math.abs(buffer.readf32(Sizes, CompOff)), math.abs(buffer.readf32(Sizes, CompOff + 4)), math.abs(buffer.readf32(Sizes, CompOff + 8))
		const MaxAxisSplits = if ShapeId == SHAPE_PLANE then PLANE_MAX_AXIS_SPLITS else CUBE_MAX_AXIS_SPLITS :: number
		const SplitsX = if SizeX > AxisSplitMin then math.clamp(math.floor(SizeX * InvMeanSize + 0.5), 1, MaxAxisSplits) else 1 :: number
		const SplitsY = if ShapeId ~= SHAPE_PLANE and SizeY > AxisSplitMin then math.clamp(math.floor(SizeY * InvMeanSize + 0.5), 1, MaxAxisSplits) else 1 :: number
		const SplitsZ = if SizeZ > AxisSplitMin then math.clamp(math.floor(SizeZ * InvMeanSize + 0.5), 1, MaxAxisSplits) else 1 :: number
		const TotalCells = SplitsX * SplitsY * SplitsZ :: number
		if TotalCells <= 1 or OutCount + TotalCells > MaxOutEntries or SubCount + TotalCells > MaxSubParts then
			if OutCount < MaxOutEntries then
				const WOff = OutCount * 4 :: number
				buffer.writeu32(SortedIds, WOff, ZeroIdx); buffer.writef32(SortedDepths, WOff, OrigDepth); OutCount += 1
			end
			continue
		end

		const PosX, PosY, PosZ = buffer.readf32(Positions, CompOff), buffer.readf32(Positions, CompOff + 4), buffer.readf32(Positions, CompOff + 8)
		local RightX, RightY, RightZ, UpX, UpY, UpZ, LookX, LookY, LookZ = 1, 0, 0, 0, 1, 0, 0, 0, -1
		if not bit32.btest(PropReg, IS_AABB_MASK) then
			const DirOff = ZeroIdx * DIRECTION_STRIDE :: number
			RightX, RightY, RightZ = buffer.readf32(Directions, DirOff), buffer.readf32(Directions, DirOff + 4), buffer.readf32(Directions, DirOff + 8)
			UpX, UpY, UpZ = buffer.readf32(Directions, DirOff + 12), buffer.readf32(Directions, DirOff + 16), buffer.readf32(Directions, DirOff + 20)
			LookX, LookY, LookZ = buffer.readf32(Directions, DirOff + 24), buffer.readf32(Directions, DirOff + 28), buffer.readf32(Directions, DirOff + 32)
			if RightX * RightX + RightY * RightY + RightZ * RightZ < 0.5 then
				RightX, RightY, RightZ, UpX, UpY, UpZ, LookX, LookY, LookZ = 1, 0, 0, 0, 1, 0, 0, 0, -1
			end
		end

		const SubSX, SubSY, SubSZ = SizeX / SplitsX, SizeY / SplitsY, SizeZ / SplitsZ
		const SubRadius = (SubSX + SubSY + SubSZ) * RADIUS_PADDING_FACTOR :: number
		const StartLX, StartLY, StartLZ = -0.5 * SizeX + 0.5 * SubSX, -0.5 * SizeY + 0.5 * SubSY, -0.5 * SizeZ + 0.5 * SubSZ
		const HollowInterior = (ShapeId == SHAPE_CUBE and SplitsX > 2 and SplitsY > 2 and SplitsZ > 2) :: boolean
		for ix = 0, SplitsX - 1 do
			const OffLX = StartLX + ix * SubSX :: number
			const BaseX, BaseY, BaseZ = PosX + RightX * OffLX, PosY + RightY * OffLX, PosZ + RightZ * OffLX
			const InnerX = (HollowInterior and ix > 0 and ix < SplitsX - 1) :: boolean
			for iy = 0, SplitsY - 1 do
				const OffLY = StartLY + iy * SubSY :: number
				const RowX, RowY, RowZ = BaseX + UpX * OffLY, BaseY + UpY * OffLY, BaseZ + UpZ * OffLY
				const InnerXY = (InnerX and iy > 0 and iy < SplitsY - 1) :: boolean
				for iz = 0, SplitsZ - 1 do
					if InnerXY and iz > 0 and iz < SplitsZ - 1 then continue end
					const OffLZ = StartLZ + iz * SubSZ :: number
					const SubPX, SubPY, SubPZ = RowX + LookX * OffLZ, RowY + LookY * OffLZ, RowZ + LookZ * OffLZ
					const Rel = vector.create(SubPX - CamPos.x, SubPY - CamPos.y, SubPZ - CamPos.z)
					const ForwardZ = vector.dot(Rel, CamLook) :: number
					if ForwardZ + SubRadius < NEAR_CLIP or ForwardZ - SubRadius > FAR_CLIP then continue end
					const ClampedZ = math.max(ForwardZ + SubRadius, NEAR_CLIP) :: number
					if math.abs(vector.dot(Rel, CamRight)) - SubRadius > ClampedZ * GuardX or math.abs(vector.dot(Rel, CamUp)) - SubRadius > ClampedZ * GuardY then continue end

					const SubCompOff = SubCount * COMPONENT_STRIDE :: number
					buffer.writef32(SubPositions, SubCompOff, SubPX); buffer.writef32(SubPositions, SubCompOff + 4, SubPY); buffer.writef32(SubPositions, SubCompOff + 8, SubPZ)
					buffer.writef32(SubSizes, SubCompOff, SubSX); buffer.writef32(SubSizes, SubCompOff + 4, SubSY); buffer.writef32(SubSizes, SubCompOff + 8, SubSZ)
					buffer.writeu32(SubParentIdxs, SubCount * 4, ZeroIdx)
					SubCount += 1
					const OutOff = OutCount * 4 :: number
					buffer.writeu32(SortedIds, OutOff, bit32.bor(VIRTUAL_SUB_BIT, SubCount))
					buffer.writef32(SortedDepths, OutOff, ForwardZ - SubRadius)
					OutCount += 1
				end
			end
		end
	end
	Sub.SubCount = SubCount
	return OutCount, true
end

--[=[
	Copies sorted `(Ids, Sub)` entries into `Out` (`PackedStorage`) for callers using `PackFrontToBack`.
	@param Ids buffer -- Sorted `u32` entity/sub-cell key buffer.
	@param FilteredCount number -- Number of active entries in `Ids`.
	@param Sub SubScratch -- Virtual subdivision scratch data.
	@param Storage EcsTypes.EcsStorageTable -- Source ECS storage buffers.
	@param Out EntityBvh.PackedStorage -- Destination packed component buffers.
]=]
function ViewCullingHelper.PackSortedIntoBuffers(
	Ids: buffer, FilteredCount: number, Sub: SubScratch, Storage: EcsTypes.EcsStorageTable, Out: EntityBvh.PackedStorage
)
	const SrcPos, SrcSize, SrcDir, SrcVis, SrcSet = Storage.Position, Storage.Size, Storage.Direction, Storage.Visual, Storage.Settings
	const SubPos, SubSize, SubParents = Sub.SubPositions, Sub.SubSizes, Sub.SubParentIdxs
	for Slot = 0, FilteredCount - 1 do
		const Key = buffer.readu32(Ids, Slot * 4) :: number
		const DstComp = Slot * COMPONENT_STRIDE :: number
		if bit32.btest(Key, VIRTUAL_SUB_BIT) then
			const SubIdx = bit32.band(Key, SUB_INDEX_MASK) - 1 :: number
			const ParentIdx = buffer.readu32(SubParents, SubIdx * 4) :: number
			const SubCompOff = SubIdx * COMPONENT_STRIDE :: number
			const PropReg = buffer.readu32(SrcSet, ParentIdx * SETTINGS_STRIDE) :: number
			buffer.copy(Out.Position, DstComp, SubPos, SubCompOff, COMPONENT_STRIDE)
			buffer.copy(Out.Size, DstComp, SubSize, SubCompOff, COMPONENT_STRIDE)
			if not bit32.btest(PropReg, IS_AABB_MASK) then
				buffer.copy(Out.Direction, Slot * DIRECTION_STRIDE, SrcDir, ParentIdx * DIRECTION_STRIDE, DIRECTION_STRIDE)
			end
			buffer.writeu32(Out.Visual, Slot * VISUAL_STRIDE, buffer.readu32(SrcVis, ParentIdx * VISUAL_STRIDE))
			buffer.writeu32(Out.Settings, Slot * SETTINGS_STRIDE, PropReg)
		else
			const SrcComp = Key * COMPONENT_STRIDE :: number
			const PropReg = buffer.readu32(SrcSet, Key * SETTINGS_STRIDE) :: number
			buffer.copy(Out.Position, DstComp, SrcPos, SrcComp, COMPONENT_STRIDE)
			buffer.copy(Out.Size, DstComp, SrcSize, SrcComp, COMPONENT_STRIDE)
			if not bit32.btest(PropReg, IS_AABB_MASK) then
				buffer.copy(Out.Direction, Slot * DIRECTION_STRIDE, SrcDir, Key * DIRECTION_STRIDE, DIRECTION_STRIDE)
			end
			buffer.writeu32(Out.Visual, Slot * VISUAL_STRIDE, buffer.readu32(SrcVis, Key * VISUAL_STRIDE))
			buffer.writeu32(Out.Settings, Slot * SETTINGS_STRIDE, PropReg)
		end
	end
end

--[=[
	Reloads tunable subdivision and sort thresholds from `RenderConfig`.
]=]
function ViewCullingHelper.Reconfigure()
	RADIUS_PADDING_FACTOR = RenderConfig.CullingRadiusPaddingFactor * RenderConfig.CullingPaddingAmount :: number
	PLANE_MAX_AXIS_SPLITS = RenderConfig.SubdividePlaneMaxAxisSplits :: number
	PLANE_TRIGGER_MULT = RenderConfig.SubdividePlaneTriggerMultiplier :: number
	CUBE_MAX_AXIS_SPLITS = RenderConfig.SubdivideCubeMaxAxisSplits :: number
	CUBE_TRIGGER_MULT = RenderConfig.SubdivideCubeTriggerMultiplier :: number
	AXIS_SPLIT_MULT = RenderConfig.SubdivideAxisMinMultiplier :: number
	ViewSortHelper.Reconfigure()
end

return ViewCullingHelper
