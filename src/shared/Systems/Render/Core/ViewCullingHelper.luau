--!strict
--!native
--!optimize 2

--[=[
	@class ViewCullingHelper
	Introsort front-to-back depth ordering and virtual plane/cube subdivision for `ViewCulling`.
]=]

const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const ConfigsFolder = SharedFolder:WaitForChild("Configs")
const RenderConfig = require(ConfigsFolder:WaitForChild("RenderConfig"))
const EcsConfigs = require(ConfigsFolder:WaitForChild("EcsConfigs"))
const SettingsComponent = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Ecs"))

const COMPONENT_STRIDE = EcsConfigs.PositionStride :: number
const DIRECTION_STRIDE = EcsConfigs.DirectionStride :: number
const SETTINGS_STRIDE = EcsConfigs.SettingsStride :: number
const SHAPE_ID_SHIFT = SettingsComponent.ShapeIdBitOffset :: number
const MAX_SHAPE_ID = SettingsComponent.MaxShapeId :: number
local INSERTION_SORT_THRESHOLD = RenderConfig.CleanerInsertionSortThreshold :: number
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
	Capacity: number,
	SubPositions: buffer,
	SubSizes: buffer,
	SubParentIdxs: buffer,
	MassiveIdxs: buffer,
	MassiveDepths: buffer,
}

local ViewCullingHelper = { VirtualSubBit = VIRTUAL_SUB_BIT, SubIndexMask = SUB_INDEX_MASK }

local function insertionSortAscending(DepthsBuffer: buffer, IdsBuffer: buffer, Low: number, High: number)
	for i = Low + 1, High do
		const KeyOffset = i * 4 :: number
		const KeyDepth, KeyId = buffer.readf32(DepthsBuffer, KeyOffset), buffer.readu32(IdsBuffer, KeyOffset)
		local ScanIdx = i - 1 :: number
		while ScanIdx >= Low do
			const ScanOffset = ScanIdx * 4 :: number
			const ScanDepth, ScanId = buffer.readf32(DepthsBuffer, ScanOffset), buffer.readu32(IdsBuffer, ScanOffset)
			if ScanDepth < KeyDepth or (ScanDepth == KeyDepth and ScanId <= KeyId) then break end
			buffer.writef32(DepthsBuffer, ScanOffset + 4, ScanDepth); buffer.writeu32(IdsBuffer, ScanOffset + 4, ScanId)
			ScanIdx -= 1
		end
		const InsertOffset = (ScanIdx + 1) * 4 :: number
		buffer.writef32(DepthsBuffer, InsertOffset, KeyDepth); buffer.writeu32(IdsBuffer, InsertOffset, KeyId)
	end
end

local function partitionAscending(DepthsBuffer: buffer, IdsBuffer: buffer, Low: number, High: number): (number, number)
	const Mid = (Low + High) // 2 :: number
	const LowOff, MidOff, HighOff = Low * 4, Mid * 4, High * 4
	local dL, idL = buffer.readf32(DepthsBuffer, LowOff), buffer.readu32(IdsBuffer, LowOff)
	local dM, idM = buffer.readf32(DepthsBuffer, MidOff), buffer.readu32(IdsBuffer, MidOff)
	if dL > dM or (dL == dM and idL > idM) then dL, dM, idL, idM = dM, dL, idM, idL end
	local dH, idH = buffer.readf32(DepthsBuffer, HighOff), buffer.readu32(IdsBuffer, HighOff)
	if dL > dH or (dL == dH and idL > idH) then dL, dH, idL, idH = dH, dL, idH, idL end
	if dM > dH or (dM == dH and idM > idH) then dM, dH, idM, idH = dH, dM, idH, idM end
	buffer.writef32(DepthsBuffer, LowOff, dL); buffer.writeu32(IdsBuffer, LowOff, idL)
	buffer.writef32(DepthsBuffer, MidOff, dM); buffer.writeu32(IdsBuffer, MidOff, idM)
	buffer.writef32(DepthsBuffer, HighOff, dH); buffer.writeu32(IdsBuffer, HighOff, idH)

	const PivotDepth, PivotId = dM, idM
	local Left, Right = Low, High
	while Left <= Right do
		local LeftD, LeftId = 0, 0
		while Left <= High do
			const LeftOff = Left * 4 :: number
			LeftD, LeftId = buffer.readf32(DepthsBuffer, LeftOff), buffer.readu32(IdsBuffer, LeftOff)
			if LeftD > PivotDepth or (LeftD == PivotDepth and LeftId >= PivotId) then break end
			Left += 1
		end
		local RightD, RightId = 0, 0
		while Right >= Low do
			const RightOff = Right * 4 :: number
			RightD, RightId = buffer.readf32(DepthsBuffer, RightOff), buffer.readu32(IdsBuffer, RightOff)
			if RightD < PivotDepth or (RightD == PivotDepth and RightId <= PivotId) then break end
			Right -= 1
		end
		if Left <= Right then
			const LOff, ROff = Left * 4, Right * 4
			buffer.writef32(DepthsBuffer, LOff, RightD); buffer.writeu32(IdsBuffer, LOff, RightId)
			buffer.writef32(DepthsBuffer, ROff, LeftD); buffer.writeu32(IdsBuffer, ROff, LeftId)
			Left += 1; Right -= 1
		end
	end
	return Left, Right
end

function ViewCullingHelper.SortAscendingByDepth(DepthsBuffer: buffer, IdsBuffer: buffer, Count: number, StackBuffer: buffer)
	if Count <= 1 then return end
	const MaxStackPairs = buffer.len(StackBuffer) // 8 :: number
	local Low, High, StackTop = 0, Count - 1, 0
	while true do
		if High - Low < INSERTION_SORT_THRESHOLD then
			if Low < High then insertionSortAscending(DepthsBuffer, IdsBuffer, Low, High) end
			if StackTop == 0 then return end
			StackTop -= 1
			const PopOff = StackTop * 8 :: number
			Low, High = buffer.readu32(StackBuffer, PopOff), buffer.readu32(StackBuffer, PopOff + 4)
			continue
		end
		const NextLeft, NextRight = partitionAscending(DepthsBuffer, IdsBuffer, Low, High)
		if (NextRight - Low) > (High - NextLeft) then
			if Low < NextRight and StackTop < MaxStackPairs then
				const PushOff = StackTop * 8 :: number
				buffer.writeu32(StackBuffer, PushOff, Low); buffer.writeu32(StackBuffer, PushOff + 4, NextRight)
				StackTop += 1
			end
			Low = NextLeft
		else
			if NextLeft < High and StackTop < MaxStackPairs then
				const PushOff = StackTop * 8 :: number
				buffer.writeu32(StackBuffer, PushOff, NextLeft); buffer.writeu32(StackBuffer, PushOff + 4, High)
				StackTop += 1
			end
			High = NextRight
		end
	end
end

function ViewCullingHelper.ExpandMassiveCandidates(
	SortedIds: buffer, SortedDepths: buffer, BaseVisibleCount: number, BaseNeedsSort: boolean,
	MaxOutEntries: number, Sub: SubScratch,
	Positions: buffer, Sizes: buffer, Directions: buffer, Settings: buffer,
	CamPos: vector, CamRight: vector, CamUp: vector, CamLook: vector, GuardX: number, GuardY: number
): (number, boolean)
	if BaseVisibleCount <= 0 then return 0, BaseNeedsSort end
	local SumAxes, MaxPlaneAxis, MaxCubeAxis = 0, 0, 0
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

	const MeanSize = math.max(1, SumAxes / (BaseVisibleCount * 3)) :: number
	const PlaneTrigger, CubeTrigger = MeanSize * PLANE_TRIGGER_MULT, MeanSize * CUBE_TRIGGER_MULT
	if MaxPlaneAxis <= PlaneTrigger and MaxCubeAxis <= CubeTrigger then return BaseVisibleCount, BaseNeedsSort end

	const AxisSplitMin, InvMeanSize = MeanSize * AXIS_SPLIT_MULT, 1 / MeanSize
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
		const ShapeId = bit32.band(bit32.rshift(buffer.readu32(Settings, ZeroIdx * SETTINGS_STRIDE), SHAPE_ID_SHIFT), MAX_SHAPE_ID) :: number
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
		const DirOff = ZeroIdx * DIRECTION_STRIDE :: number
		local RightX, RightY, RightZ = buffer.readf32(Directions, DirOff), buffer.readf32(Directions, DirOff + 4), buffer.readf32(Directions, DirOff + 8)
		local UpX, UpY, UpZ = buffer.readf32(Directions, DirOff + 12), buffer.readf32(Directions, DirOff + 16), buffer.readf32(Directions, DirOff + 20)
		local LookX, LookY, LookZ = buffer.readf32(Directions, DirOff + 24), buffer.readf32(Directions, DirOff + 28), buffer.readf32(Directions, DirOff + 32)
		if RightX * RightX + RightY * RightY + RightZ * RightZ < 0.5 then
			RightX, RightY, RightZ, UpX, UpY, UpZ, LookX, LookY, LookZ = 1, 0, 0, 0, 1, 0, 0, 0, -1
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
					if math.abs(vector.dot(Rel, CamRight)) - SubRadius > ClampedZ * GuardX then continue end
					if math.abs(vector.dot(Rel, CamUp)) - SubRadius > ClampedZ * GuardY then continue end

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
	return OutCount, true
end

--[=[
	Re-reads the subdivision and sort tunables from `RenderConfig`. Called by `ViewCulling.Reconfigure`.
]=]
function ViewCullingHelper.Reconfigure()
	INSERTION_SORT_THRESHOLD = RenderConfig.CleanerInsertionSortThreshold :: number
	RADIUS_PADDING_FACTOR = RenderConfig.CullingRadiusPaddingFactor * RenderConfig.CullingPaddingAmount :: number
	PLANE_MAX_AXIS_SPLITS = RenderConfig.SubdividePlaneMaxAxisSplits :: number
	PLANE_TRIGGER_MULT = RenderConfig.SubdividePlaneTriggerMultiplier :: number
	CUBE_MAX_AXIS_SPLITS = RenderConfig.SubdivideCubeMaxAxisSplits :: number
	CUBE_TRIGGER_MULT = RenderConfig.SubdivideCubeTriggerMultiplier :: number
	AXIS_SPLIT_MULT = RenderConfig.SubdivideAxisMinMultiplier :: number
end

return ViewCullingHelper
