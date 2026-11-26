--!strict
--!native
--!optimize 2

--[=[
	@class CleanerHelper
	Synchronizes visible, BVH frustum-culled client entities from ObjectStorage into RenderECSStorage,
	subdivides oversized Cube/Plane entities into temporary frustum-culled sub-parts, and sorts
	strictly front-to-back (`ForwardZ - Radius` ascending) for Early-Z and Tile Hi-Z rejection.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const RenderRoot = SharedFolder:WaitForChild("Utilities"):WaitForChild("Render")

-- Libraries --
const SystemsConfigs = require(SharedFolder:WaitForChild("SystemsConfigs"))
const ECSMain = require(SharedFolder:WaitForChild("ECSMain"))
const ViewCulling = require(RenderRoot:WaitForChild("Core"):WaitForChild("ViewCulling"))
const RenderBVHHelper = require(script.Parent:WaitForChild("RenderBVHHelper"))

-- Configs --
const COMPONENT_STRIDE = SystemsConfigs.ECSComponentStride :: number
const DIRECTION_STRIDE = SystemsConfigs.ECSDirectionStride :: number
const VISUAL_STRIDE = SystemsConfigs.ECSVisualStride :: number
const PROPERTIES_STRIDE = SystemsConfigs.ECSPropertiesStride :: number
const RADIUS_PADDING_FACTOR = SystemsConfigs.CullingRadiusPaddingFactor * SystemsConfigs.CullingPaddingAmount :: number
const FLAG_IS_VISIBLE = bit32.lshift(1, 2) :: number

const SORT_STACK_BYTES = SystemsConfigs.CleanerSortStackDepth * 8 :: number
const INSERTION_SORT_THRESHOLD = SystemsConfigs.CleanerInsertionSortThreshold :: number
const DEFAULT_MEAN_PART_SIZE = SystemsConfigs.CleanerDefaultMeanPartSize :: number
const PLAYER_MOVE_THRESHOLD = SystemsConfigs.CleanerPlayerMoveThreshold :: number

const VIRTUAL_SUB_BIT = 0x80000000 :: number
const SUB_INDEX_MASK = 0x7FFFFFFF :: number
const PLANE_MAX_AXIS_SPLITS = SystemsConfigs.SubdividePlaneMaxAxisSplits :: number
const PLANE_TRIGGER_MULT = SystemsConfigs.SubdividePlaneTriggerMultiplier :: number
const CUBE_MAX_AXIS_SPLITS = SystemsConfigs.SubdivideCubeMaxAxisSplits :: number
const CUBE_TRIGGER_MULT = SystemsConfigs.SubdivideCubeTriggerMultiplier :: number
const AXIS_SPLIT_MULT = SystemsConfigs.SubdivideAxisMinMultiplier :: number
const SHAPE_CUBE = 0 :: number
const SHAPE_PLANE = 4 :: number

export type SubdivideState = {
	MaxSubParts: number,
	LastEntityCount: number,
	LastActiveCount: number,
	MeanPartSize: number,
	HasMassiveCandidate: boolean,
	SubPositions: buffer,
	SubSizes: buffer,
	SubParentIds: buffer,
	MassiveDepths: buffer,
}

export type CleanerState = {
	ObjectStorage: ECSMain.ECSStorage,
	RenderStorage: ECSMain.ECSStorage,
	RenderBVH: RenderBVHHelper.RenderBVHState,
	Subdivide: SubdivideState,
	MaxEntities: number,
	PreviousVisibleCount: number,
	RenderSlotByObjectId: buffer,
	ObjectIdByRenderSlot: buffer,
	CandidateIds: buffer,
	SortedObjectIds: buffer,
	SortedDepths: buffer,
	SortStack: buffer,
	LastCamCFrame: CFrame?,
	LastCamFOV: number,
	LastPlayerPos: Vector3,
	LastEntityCount: number,
	LastActiveCount: number,
}

-- Tables --
local CleanerHelper = {
	VirtualSubBit = VIRTUAL_SUB_BIT,
}

-- Local Functions --

local function insertionSortAscending(DepthsBuffer: buffer, IdsBuffer: buffer, Low: number, High: number)
	for i = Low + 1, High do
		const KeyOffset = i * 4 :: number
		const KeyDepth = buffer.readf32(DepthsBuffer, KeyOffset) :: number
		const KeyId = buffer.readu32(IdsBuffer, KeyOffset) :: number
		local ScanIdx = i - 1 :: number

		while ScanIdx >= Low do
			const ScanOffset = ScanIdx * 4 :: number
			const ScanDepth = buffer.readf32(DepthsBuffer, ScanOffset) :: number
			const ScanId = buffer.readu32(IdsBuffer, ScanOffset) :: number
			if ScanDepth < KeyDepth or (ScanDepth == KeyDepth and ScanId <= KeyId) then
				break
			end
			buffer.writef32(DepthsBuffer, ScanOffset + 4, ScanDepth)
			buffer.writeu32(IdsBuffer, ScanOffset + 4, ScanId)
			ScanIdx -= 1
		end

		const InsertOffset = (ScanIdx + 1) * 4 :: number
		buffer.writef32(DepthsBuffer, InsertOffset, KeyDepth)
		buffer.writeu32(IdsBuffer, InsertOffset, KeyId)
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
			buffer.writef32(DepthsBuffer, LOff, RightD)
			buffer.writeu32(IdsBuffer, LOff, RightId)
			buffer.writef32(DepthsBuffer, ROff, LeftD)
			buffer.writeu32(IdsBuffer, ROff, LeftId)
			Left += 1; Right -= 1
		end
	end
	return Left, Right
end

local function getMeanPartSize(
	SubState: SubdivideState,
	ObjectStorage: ECSMain.ECSStorage,
	MaxEntities: number
): (number, boolean)
	const Counts = ObjectStorage.ECSData.GetCounts()
	const EntityCount = math.clamp(Counts.EntityECSCount :: number, 0, MaxEntities) :: number
	const ActiveCount = Counts.ActiveEntityCount :: number
	if EntityCount == SubState.LastEntityCount and ActiveCount == SubState.LastActiveCount then
		return SubState.MeanPartSize, SubState.HasMassiveCandidate
	end

	SubState.LastEntityCount = EntityCount
	SubState.LastActiveCount = ActiveCount
	if EntityCount <= 0 or ActiveCount <= 0 then
		SubState.MeanPartSize = DEFAULT_MEAN_PART_SIZE
		SubState.HasMassiveCandidate = false
		return DEFAULT_MEAN_PART_SIZE, false
	end

	const ActiveFlags = ObjectStorage.ECSData.GetActiveFlags() :: buffer
	const Sizes = ObjectStorage.SizeData.GetData() :: buffer
	const Properties = ObjectStorage.PropertiesData.GetData() :: buffer
	local SumAxes = 0 :: number
	local VisibleTotal = 0 :: number
	local MaxPlaneAxis = 0 :: number
	local MaxCubeAxis = 0 :: number

	for EntityId = 1, EntityCount do
		if buffer.readu8(ActiveFlags, EntityId - 1) == 0 then continue end
		const PropReg = buffer.readu32(Properties, (EntityId - 1) * PROPERTIES_STRIDE) :: number
		if not bit32.btest(PropReg, FLAG_IS_VISIBLE) then continue end
		const CompOff = (EntityId - 1) * COMPONENT_STRIDE :: number
		const SX = math.abs(buffer.readf32(Sizes, CompOff)) :: number
		const SY = math.abs(buffer.readf32(Sizes, CompOff + 4)) :: number
		const SZ = math.abs(buffer.readf32(Sizes, CompOff + 8)) :: number
		SumAxes += SX + SY + SZ
		VisibleTotal += 1
		const ShapeId = bit32.band(bit32.rshift(PropReg, 13), 7) :: number
		if ShapeId == SHAPE_PLANE then
			const M = math.max(SX, SY, SZ) :: number
			if M > MaxPlaneAxis then MaxPlaneAxis = M end
		elseif ShapeId == SHAPE_CUBE then
			const M = math.max(SX, SY, SZ) :: number
			if M > MaxCubeAxis then MaxCubeAxis = M end
		end
	end

	const ComputedMean = if VisibleTotal > 0 then math.max(1, SumAxes / (VisibleTotal * 3)) else DEFAULT_MEAN_PART_SIZE :: number
	const HasMassive = (MaxPlaneAxis > ComputedMean * PLANE_TRIGGER_MULT or MaxCubeAxis > ComputedMean * CUBE_TRIGGER_MULT) :: boolean
	SubState.MeanPartSize = ComputedMean
	SubState.HasMassiveCandidate = HasMassive
	return ComputedMean, HasMassive
end

local function expandMassiveCandidates(
	State: CleanerState,
	BaseVisibleCount: number,
	BaseNeedsSort: boolean,
	AnyDirty: boolean
): (number, boolean)
	if BaseVisibleCount <= 0 then
		return 0, BaseNeedsSort
	end

	const SubState = State.Subdivide
	const ObjectStorage = State.ObjectStorage
	const MaxEntities = State.MaxEntities
	const SortedObjectIds = State.SortedObjectIds
	const SortedDepths = State.SortedDepths
	const ScratchMassiveIds = State.CandidateIds

	const MeanSize: number, HasMassive: boolean = getMeanPartSize(SubState, ObjectStorage, MaxEntities)
	if not HasMassive and not AnyDirty then
		return BaseVisibleCount, BaseNeedsSort
	end
	const PlaneTriggerSize = MeanSize * PLANE_TRIGGER_MULT :: number
	const CubeTriggerSize = MeanSize * CUBE_TRIGGER_MULT :: number
	const AxisSplitMin = MeanSize * AXIS_SPLIT_MULT :: number
	const InvMeanSize = 1 / MeanSize :: number
	const ObjPositions = ObjectStorage.PositionData.GetData() :: buffer
	const ObjSizes = ObjectStorage.SizeData.GetData() :: buffer
	const ObjDirections = ObjectStorage.DirectionsData.GetData() :: buffer
	const ObjProperties = ObjectStorage.PropertiesData.GetData() :: buffer
	const MassiveDepths = SubState.MassiveDepths :: buffer
	local KeptCount, MassiveCount = 0, 0

	for idx = 0, BaseVisibleCount - 1 do
		const ReadOff = idx * 4 :: number
		const ObjId = buffer.readu32(SortedObjectIds, ReadOff) :: number
		const OrigDepth = buffer.readf32(SortedDepths, ReadOff) :: number
		const ShapeId = bit32.band(bit32.rshift(buffer.readu32(ObjProperties, (ObjId - 1) * PROPERTIES_STRIDE), 13), 7) :: number
		const CompOff = (ObjId - 1) * COMPONENT_STRIDE :: number
		const TriggerLimit = if ShapeId == SHAPE_PLANE then PlaneTriggerSize elseif ShapeId == SHAPE_CUBE then CubeTriggerSize else math.huge :: number
		const MaxAxis = math.max(
			math.abs(buffer.readf32(ObjSizes, CompOff)),
			math.abs(buffer.readf32(ObjSizes, CompOff + 4)),
			math.abs(buffer.readf32(ObjSizes, CompOff + 8))
		)
		if MaxAxis > TriggerLimit then
			const MOff = MassiveCount * 4 :: number
			buffer.writeu32(ScratchMassiveIds, MOff, ObjId)
			buffer.writef32(MassiveDepths, MOff, OrigDepth)
			MassiveCount += 1
		else
			if KeptCount ~= idx then
				const WriteOff = KeptCount * 4 :: number
				buffer.writeu32(SortedObjectIds, WriteOff, ObjId)
				buffer.writef32(SortedDepths, WriteOff, OrigDepth)
			end
			KeptCount += 1
		end
	end

	if MassiveCount == 0 then
		return BaseVisibleCount, BaseNeedsSort
	end

	const OrigX, OrigY, OrigZ, CamLookX, CamLookY, CamLookZ, CamRightX, CamRightY, CamRightZ, CamUpX, CamUpY, CamUpZ, TanX, TanY, NearClip, FarClip =
		ViewCulling.GetFrustumParams()
	const SubPositions, SubSizes, SubParentIds = SubState.SubPositions, SubState.SubSizes, SubState.SubParentIds
	const MaxSubParts = SubState.MaxSubParts :: number
	local OutCount, SubCount = KeptCount, 0

	for m = 0, MassiveCount - 1 do
		const MOff = m * 4 :: number
		const ObjId = buffer.readu32(ScratchMassiveIds, MOff) :: number
		const OrigDepth = buffer.readf32(MassiveDepths, MOff) :: number
		const ShapeId = bit32.band(bit32.rshift(buffer.readu32(ObjProperties, (ObjId - 1) * PROPERTIES_STRIDE), 13), 7) :: number
		const CompOff = (ObjId - 1) * COMPONENT_STRIDE :: number
		const SizeX = math.abs(buffer.readf32(ObjSizes, CompOff)) :: number
		const SizeY = math.abs(buffer.readf32(ObjSizes, CompOff + 4)) :: number
		const SizeZ = math.abs(buffer.readf32(ObjSizes, CompOff + 8)) :: number

		const MaxAxisSplits = if ShapeId == SHAPE_PLANE then PLANE_MAX_AXIS_SPLITS else CUBE_MAX_AXIS_SPLITS :: number
		const SplitsX = if SizeX > AxisSplitMin then math.clamp(math.floor(SizeX * InvMeanSize + 0.5), 1, MaxAxisSplits) else 1 :: number
		const SplitsY = if ShapeId ~= SHAPE_PLANE and SizeY > AxisSplitMin then math.clamp(math.floor(SizeY * InvMeanSize + 0.5), 1, MaxAxisSplits) else 1 :: number
		const SplitsZ = if SizeZ > AxisSplitMin then math.clamp(math.floor(SizeZ * InvMeanSize + 0.5), 1, MaxAxisSplits) else 1 :: number
		const TotalCells = SplitsX * SplitsY * SplitsZ :: number

		if TotalCells <= 1 or OutCount + TotalCells > MaxEntities or SubCount + TotalCells > MaxSubParts then
			if OutCount < MaxEntities then
				const WriteOff = OutCount * 4 :: number
				buffer.writeu32(SortedObjectIds, WriteOff, ObjId)
				buffer.writef32(SortedDepths, WriteOff, OrigDepth)
				OutCount += 1
			end
			continue
		end

		const PosX, PosY, PosZ = buffer.readf32(ObjPositions, CompOff), buffer.readf32(ObjPositions, CompOff + 4), buffer.readf32(ObjPositions, CompOff + 8)
		const DirOff = (ObjId - 1) * DIRECTION_STRIDE :: number
		local LookX, LookY, LookZ = buffer.readf32(ObjDirections, DirOff), buffer.readf32(ObjDirections, DirOff + 4), buffer.readf32(ObjDirections, DirOff + 8)
		local UpX, UpY, UpZ = buffer.readf32(ObjDirections, DirOff + 12), buffer.readf32(ObjDirections, DirOff + 16), buffer.readf32(ObjDirections, DirOff + 20)
		local RightX, RightY, RightZ = buffer.readf32(ObjDirections, DirOff + 24), buffer.readf32(ObjDirections, DirOff + 28), buffer.readf32(ObjDirections, DirOff + 32)
		if RightX * RightX + RightY * RightY + RightZ * RightZ < 0.5 then
			LookX, LookY, LookZ, UpX, UpY, UpZ, RightX, RightY, RightZ = 0, 0, -1, 0, 1, 0, 1, 0, 0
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
					const RelX, RelY, RelZ = SubPX - OrigX, SubPY - OrigY, SubPZ - OrigZ
					const ForwardZ = RelX * CamLookX + RelY * CamLookY + RelZ * CamLookZ :: number
					if ForwardZ + SubRadius < NearClip or ForwardZ - SubRadius > FarClip then continue end
					const LocalX = RelX * CamRightX + RelY * CamRightY + RelZ * CamRightZ :: number
					const LocalY = RelX * CamUpX + RelY * CamUpY + RelZ * CamUpZ :: number
					if math.abs(LocalX) - SubRadius > ForwardZ * TanX or math.abs(LocalY) - SubRadius > ForwardZ * TanY then continue end

					const SubCompOff = SubCount * COMPONENT_STRIDE :: number
					buffer.writef32(SubPositions, SubCompOff, SubPX)
					buffer.writef32(SubPositions, SubCompOff + 4, SubPY)
					buffer.writef32(SubPositions, SubCompOff + 8, SubPZ)
					buffer.writef32(SubSizes, SubCompOff, SubSX)
					buffer.writef32(SubSizes, SubCompOff + 4, SubSY)
					buffer.writef32(SubSizes, SubCompOff + 8, SubSZ)
					buffer.writeu32(SubParentIds, SubCount * 4, ObjId)
					SubCount += 1

					const OutOff = OutCount * 4 :: number
					buffer.writeu32(SortedObjectIds, OutOff, bit32.bor(VIRTUAL_SUB_BIT, SubCount))
					buffer.writef32(SortedDepths, OutOff, ForwardZ - SubRadius)
					OutCount += 1
				end
			end
		end
	end

	return OutCount, true
end

local function writeVirtualRenderSlot(
	State: CleanerState,
	SortedKey: number,
	RenderSlot: number,
	ObjDirections: buffer, ObjVisuals: buffer, ObjProperties: buffer,
	RenPositions: buffer, RenSizes: buffer, RenDirections: buffer, RenVisuals: buffer, RenProperties: buffer
)
	const SlotMapOffset = RenderSlot * 4 :: number
	const PrevObjId = buffer.readu32(State.ObjectIdByRenderSlot, SlotMapOffset) :: number
	if PrevObjId > 0 then
		if buffer.readu32(State.RenderSlotByObjectId, PrevObjId * 4) == RenderSlot then
			buffer.writeu32(State.RenderSlotByObjectId, PrevObjId * 4, 0)
		end
		buffer.writeu32(State.ObjectIdByRenderSlot, SlotMapOffset, 0)
	end

	const SubState = State.Subdivide
	const SubIdx = bit32.band(SortedKey, SUB_INDEX_MASK) - 1 :: number
	const SrcIdx = buffer.readu32(SubState.SubParentIds, SubIdx * 4) - 1 :: number
	const SubCompOff = SubIdx * COMPONENT_STRIDE :: number
	const DstIdx = RenderSlot - 1 :: number
	const DstComp = DstIdx * COMPONENT_STRIDE :: number

	buffer.copy(RenPositions, DstComp, SubState.SubPositions, SubCompOff, COMPONENT_STRIDE)
	buffer.copy(RenSizes, DstComp, SubState.SubSizes, SubCompOff, COMPONENT_STRIDE)
	buffer.copy(RenDirections, DstIdx * DIRECTION_STRIDE, ObjDirections, SrcIdx * DIRECTION_STRIDE, DIRECTION_STRIDE)
	buffer.writeu32(RenVisuals, DstIdx * VISUAL_STRIDE, buffer.readu32(ObjVisuals, SrcIdx * VISUAL_STRIDE))
	buffer.writeu32(RenProperties, DstIdx * PROPERTIES_STRIDE, buffer.readu32(ObjProperties, SrcIdx * PROPERTIES_STRIDE))
end

-- Functions --
-- ============================================================================
-- 1. DEPTH SORTING & SLOT LIFECYCLE
-- ============================================================================

--[=[
	Sorts `Count` entries in `DepthsBuffer` and `IdsBuffer` in place front-to-back (closest first).
	@param DepthsBuffer buffer -- F32 array of front depths (`ForwardZ - Radius`).
	@param IdsBuffer buffer -- U32 array of corresponding ObjectIds or virtual sub-part keys.
	@param Count number -- Number of entries to sort.
	@param StackBuffer buffer -- Pre-allocated explicit quicksort stack buffer.
]=]
function CleanerHelper.SortAscendingByDepth(
	DepthsBuffer: buffer,
	IdsBuffer: buffer,
	Count: number,
	StackBuffer: buffer
)
	if Count <= 1 then
		return
	end

	const MaxStackPairs = buffer.len(StackBuffer) // 8 :: number
	local Low = 0 :: number
	local High = Count - 1 :: number
	local StackTop = 0 :: number

	while true do
		if High - Low < INSERTION_SORT_THRESHOLD then
			if Low < High then
				insertionSortAscending(DepthsBuffer, IdsBuffer, Low, High)
			end
			if StackTop == 0 then
				return
			end
			StackTop -= 1
			const PopOffset = StackTop * 8 :: number
			Low = buffer.readu32(StackBuffer, PopOffset)
			High = buffer.readu32(StackBuffer, PopOffset + 4)
			continue
		end

		const NextLeft, NextRight = partitionAscending(DepthsBuffer, IdsBuffer, Low, High)
		if (NextRight - Low) > (High - NextLeft) then
			if Low < NextRight and StackTop < MaxStackPairs then
				const PushOff = StackTop * 8 :: number
				buffer.writeu32(StackBuffer, PushOff, Low)
				buffer.writeu32(StackBuffer, PushOff + 4, NextRight)
				StackTop += 1
			end
			Low = NextLeft
		else
			if NextLeft < High and StackTop < MaxStackPairs then
				const PushOff = StackTop * 8 :: number
				buffer.writeu32(StackBuffer, PushOff, NextLeft)
				buffer.writeu32(StackBuffer, PushOff + 4, High)
				StackTop += 1
			end
			High = NextRight
		end
	end
end

--[=[
	Frees a despawned or culled entity's render slot in place without moving any other render slots.
	@param RenderECSData any -- RenderStorage ECSData interface.
	@param _RenderCounts any -- Unused legacy counts parameter preserved for call compatibility.
	@param RenderSlotByObjectId buffer -- U32 ObjectId-to-RenderSlot lookup table.
	@param ObjectIdByRenderSlot buffer -- U32 RenderSlot-to-ObjectId reverse lookup table.
	@param ObjectId number -- 1-based world ObjectId being removed.
	@param RenderSlot number -- 1-based render slot to delete.
]=]
function CleanerHelper.RemoveRenderEntity(
	RenderECSData: any,
	_RenderCounts: any,
	RenderSlotByObjectId: buffer,
	ObjectIdByRenderSlot: buffer,
	ObjectId: number,
	RenderSlot: number
)
	buffer.writeu32(RenderSlotByObjectId, ObjectId * 4, 0)
	buffer.writeu32(ObjectIdByRenderSlot, RenderSlot * 4, 0)
	RenderECSData.DeleteEntity(RenderSlot)
end

-- ============================================================================
-- 2. CLEANER STATE CREATION, DIRTY CHECK & RENDER STORAGE SYNC
-- ============================================================================

--[=[
	Pre-allocates reusable BVH, subdivision, mapping, and front-to-back sorting buffers.
	@param ObjectStorage ECSMain.ECSStorage -- Source world ECS storage.
	@param RenderStorage ECSMain.ECSStorage -- Target visible-entity render ECS storage.
	@return CleanerState -- Pre-allocated zero-runtime-allocation cleaner state.
]=]
function CleanerHelper.CreateCleanerState(
	ObjectStorage: ECSMain.ECSStorage,
	RenderStorage: ECSMain.ECSStorage
): CleanerState
	const ObjectPositions = ObjectStorage.PositionData.GetData() :: buffer
	const RenderPositions = RenderStorage.PositionData.GetData() :: buffer
	const MaxEntities = math.min(buffer.len(ObjectPositions), buffer.len(RenderPositions)) // COMPONENT_STRIDE :: number
	const SafeCap = math.max(1, MaxEntities) :: number

	return {
		ObjectStorage = ObjectStorage,
		RenderStorage = RenderStorage,
		RenderBVH = RenderBVHHelper.CreateState(MaxEntities),
		Subdivide = {
			MaxSubParts = SafeCap,
			LastEntityCount = -1,
			LastActiveCount = -1,
			MeanPartSize = DEFAULT_MEAN_PART_SIZE,
			HasMassiveCandidate = false,
			SubPositions = buffer.create(SafeCap * COMPONENT_STRIDE),
			SubSizes = buffer.create(SafeCap * COMPONENT_STRIDE),
			SubParentIds = buffer.create(SafeCap * 4),
			MassiveDepths = buffer.create(SafeCap * 4),
		},
		MaxEntities = MaxEntities,
		PreviousVisibleCount = -1,
		RenderSlotByObjectId = buffer.create((MaxEntities + 1) * 4),
		ObjectIdByRenderSlot = buffer.create((MaxEntities + 1) * 4),
		CandidateIds = buffer.create(MaxEntities * 4),
		SortedObjectIds = buffer.create(MaxEntities * 4),
		SortedDepths = buffer.create(MaxEntities * 4),
		SortStack = buffer.create(SORT_STACK_BYTES),
		LastCamCFrame = nil,
		LastCamFOV = -1,
		LastPlayerPos = Vector3.zero,
		LastEntityCount = -1,
		LastActiveCount = -1,
	}
end

--[=[
	Returns true when camera parameters, player offset, entity counts, or dirty flags changed
	since the previous cleaner pass, allowing stationary frames to skip culling completely.
	@param State CleanerState -- Active cleaner state.
	@param CamCFrame CFrame -- Current camera world CFrame.
	@param CamFOV number -- Current camera vertical FOV in degrees.
	@param PlayerPos Vector3 -- Current player world position.
	@return boolean -- True when RenderStorage must be re-synced.
]=]
function CleanerHelper.NeedsSync(
	State: CleanerState,
	CamCFrame: CFrame,
	CamFOV: number,
	PlayerPos: Vector3
): boolean
	const ObjectStorage = State.ObjectStorage
	const Counts = ObjectStorage.ECSData.GetCounts()
	const EntityCount = math.clamp(Counts.EntityECSCount :: number, 0, State.MaxEntities) :: number
	const ActiveCount = Counts.ActiveEntityCount :: number

	if
		State.LastCamCFrame ~= CamCFrame
		or State.LastCamFOV ~= CamFOV
		or (State.LastPlayerPos - PlayerPos).Magnitude > PLAYER_MOVE_THRESHOLD
		or State.LastEntityCount ~= EntityCount
		or State.LastActiveCount ~= ActiveCount
	then
		State.LastCamCFrame = CamCFrame
		State.LastCamFOV = CamFOV
		State.LastPlayerPos = PlayerPos
		State.LastEntityCount = EntityCount
		State.LastActiveCount = ActiveCount
		return true
	end

	const DirtyFlags = ObjectStorage.ECSData.GetDirtyFlags() :: buffer
	const WordLimit = (EntityCount // 4) * 4 :: number
	for WordOff = 0, WordLimit - 4, 4 do
		if buffer.readu32(DirtyFlags, WordOff) ~= 0 then
			return true
		end
	end
	for Idx = WordLimit, EntityCount - 1 do
		if buffer.readu8(DirtyFlags, Idx) ~= 0 then
			return true
		end
	end

	return false
end

--[=[
	Clears vacated trailing render slots `[StartSlot..EndSlot]` after visible entity count shrinks.
	@param State CleanerState -- Active cleaner state.
	@param StartSlot number -- First 1-based trailing render slot to clear.
	@param EndSlot number -- Last inclusive 1-based trailing render slot to clear.
]=]
function CleanerHelper.ReleaseTrailingSlots(State: CleanerState, StartSlot: number, EndSlot: number)
	const RenderSlotByObjectId = State.RenderSlotByObjectId :: buffer
	const ObjectIdByRenderSlot = State.ObjectIdByRenderSlot :: buffer
	const RenderProperties = State.RenderStorage.PropertiesData.GetData() :: buffer

	for Slot = StartSlot, EndSlot do
		const SlotMapOffset = Slot * 4 :: number
		const PrevObjId = buffer.readu32(ObjectIdByRenderSlot, SlotMapOffset) :: number
		if PrevObjId > 0 and buffer.readu32(RenderSlotByObjectId, PrevObjId * 4) == Slot then
			buffer.writeu32(RenderSlotByObjectId, PrevObjId * 4, 0)
		end
		buffer.writeu32(ObjectIdByRenderSlot, SlotMapOffset, 0)
	end

	const TrailingBytes = (EndSlot - StartSlot + 1) * PROPERTIES_STRIDE :: number
	buffer.fill(RenderProperties, (StartSlot - 1) * PROPERTIES_STRIDE, 0, TrailingBytes)
end

--[=[
	Queries the visible-entity BVH with active frustum planes, runs candidate dominant-occluder prepass,
	expands oversized Cube/Plane entities, sorts ascending by depth, and copies changed/dirty slots.
	@param State CleanerState -- Active cleaner state.
	@return number -- Total visible entities written into RenderStorage (`1..VisibleCount`).
]=]
function CleanerHelper.SyncRenderStorage(State: CleanerState): number
	const ObjectStorage = State.ObjectStorage
	const RenderStorage = State.RenderStorage
	const ObjectEntityCount = math.clamp(ObjectStorage.ECSData.GetCounts().EntityECSCount, 0, State.MaxEntities) :: number

	const ObjActiveFlags = ObjectStorage.ECSData.GetActiveFlags() :: buffer
	const ObjDirtyFlags = ObjectStorage.ECSData.GetDirtyFlags() :: buffer
	const ObjPositions = ObjectStorage.PositionData.GetData() :: buffer
	const ObjSizes = ObjectStorage.SizeData.GetData() :: buffer
	const ObjDirections = ObjectStorage.DirectionsData.GetData() :: buffer
	const ObjVisuals = ObjectStorage.VisualData.GetData() :: buffer
	const ObjProperties = ObjectStorage.PropertiesData.GetData() :: buffer

	local VisibleCount = 0 :: number
	local NeedsSort = false :: boolean
	if ObjectEntityCount > 0 then
		const AnyDirty = RenderBVHHelper.EnsureFresh(State.RenderBVH, ObjectStorage) :: boolean
		const CandidateCount = RenderBVHHelper.QueryFrustumCandidates(State.RenderBVH, State.CandidateIds) :: number
		if CandidateCount > 0 then
			ViewCulling.PrepassDominantOccluderCandidates(
				State.CandidateIds, CandidateCount, ObjPositions, ObjSizes, ObjProperties
			)
			VisibleCount, NeedsSort = ViewCulling.FilterCandidatesFrontToBack(
				State.CandidateIds, CandidateCount, ObjActiveFlags,
				ObjPositions, ObjSizes, ObjProperties,
				State.SortedObjectIds, State.SortedDepths
			)
			if VisibleCount > 0 then
				VisibleCount, NeedsSort = expandMassiveCandidates(State, VisibleCount, NeedsSort, AnyDirty)
			end
		end
	end

	if NeedsSort then
		CleanerHelper.SortAscendingByDepth(State.SortedDepths, State.SortedObjectIds, VisibleCount, State.SortStack)
	end

	const PrevVisible = State.PreviousVisibleCount :: number
	if VisibleCount ~= PrevVisible then
		RenderStorage.ECSData.SetEntityCount(VisibleCount)
	end

	const RenPositions = RenderStorage.PositionData.GetData() :: buffer
	const RenSizes = RenderStorage.SizeData.GetData() :: buffer
	const RenDirections = RenderStorage.DirectionsData.GetData() :: buffer
	const RenVisuals = RenderStorage.VisualData.GetData() :: buffer
	const RenProperties = RenderStorage.PropertiesData.GetData() :: buffer
	const SortedObjectIds = State.SortedObjectIds :: buffer
	const RenderSlotByObjectId = State.RenderSlotByObjectId :: buffer
	const ObjectIdByRenderSlot = State.ObjectIdByRenderSlot :: buffer

	for RenderSlot = 1, VisibleCount do
		const ObjId = buffer.readu32(SortedObjectIds, (RenderSlot - 1) * 4) :: number
		if bit32.btest(ObjId, VIRTUAL_SUB_BIT) then
			writeVirtualRenderSlot(
				State, ObjId, RenderSlot,
				ObjDirections, ObjVisuals, ObjProperties,
				RenPositions, RenSizes, RenDirections, RenVisuals, RenProperties
			)
			continue
		end

		const SlotMapOffset = RenderSlot * 4 :: number
		const PrevObjId = buffer.readu32(ObjectIdByRenderSlot, SlotMapOffset) :: number
		const SlotChanged = (PrevObjId ~= ObjId) :: boolean

		if SlotChanged then
			if PrevObjId > 0 and buffer.readu32(RenderSlotByObjectId, PrevObjId * 4) == RenderSlot then
				buffer.writeu32(RenderSlotByObjectId, PrevObjId * 4, 0)
			end
			buffer.writeu32(ObjectIdByRenderSlot, SlotMapOffset, ObjId)
			buffer.writeu32(RenderSlotByObjectId, ObjId * 4, RenderSlot)
		end

		if SlotChanged or buffer.readu8(ObjDirtyFlags, ObjId - 1) ~= 0 then
			const SrcIdx = ObjId - 1 :: number
			const DstIdx = RenderSlot - 1 :: number
			const SrcComp = SrcIdx * COMPONENT_STRIDE :: number
			const DstComp = DstIdx * COMPONENT_STRIDE :: number
			buffer.copy(RenPositions, DstComp, ObjPositions, SrcComp, COMPONENT_STRIDE)
			buffer.copy(RenSizes, DstComp, ObjSizes, SrcComp, COMPONENT_STRIDE)
			buffer.copy(RenDirections, DstIdx * DIRECTION_STRIDE, ObjDirections, SrcIdx * DIRECTION_STRIDE, DIRECTION_STRIDE)
			buffer.writeu32(RenVisuals, DstIdx * VISUAL_STRIDE, buffer.readu32(ObjVisuals, SrcIdx * VISUAL_STRIDE))
			buffer.writeu32(RenProperties, DstIdx * PROPERTIES_STRIDE, buffer.readu32(ObjProperties, SrcIdx * PROPERTIES_STRIDE))
		end
	end

	if PrevVisible > VisibleCount then
		CleanerHelper.ReleaseTrailingSlots(State, VisibleCount + 1, PrevVisible)
	end
	if ObjectEntityCount > 0 then
		buffer.fill(ObjDirtyFlags, 0, 0, ObjectEntityCount)
	end

	State.PreviousVisibleCount = VisibleCount
	return VisibleCount
end

return CleanerHelper
