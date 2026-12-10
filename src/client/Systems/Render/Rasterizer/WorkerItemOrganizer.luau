--!strict
--!optimize 2

--[=[
	@class WorkerItemOrganizer
	Pre-parallel item organizer that partitions horizontal Y-bands from older-frame
	`RasterInfoBuffer` telemetry and conservatively sorts visible entities into per-worker
	band slices before parallel execution starts.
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
const RasterInfoBuffer = require(script.Parent:WaitForChild("RasterInfoBuffer"))
const WorkerPartitionHelper = require(script.Parent:WaitForChild("WorkerPartitionHelper"))

-- Configs --
const COMPONENT_STRIDE = EcsConfigs.PositionStride :: number
const DIRECTION_STRIDE = EcsConfigs.DirectionStride :: number
const VISUAL_STRIDE = EcsConfigs.VisualStride :: number
const PROPERTIES_STRIDE = EcsConfigs.SettingsStride :: number
const RENDER_MASK = SettingsComponent.RenderMask :: number
const SHAPE_ID_SHIFT = SettingsComponent.ShapeIdBitOffset :: number
const MAX_SHAPE_ID = SettingsComponent.MaxShapeId :: number
const FACE_MASK_SHIFT = SettingsComponent.FaceMaskBitOffset :: number
const ALL_FACES_MASK = SettingsComponent.AllFacesMask :: number
const IS_AABB_MASK = SettingsComponent.IsAabbMask :: number
const MAX_WORKER_SLOTS = RenderConfig.MaxWorkerSlots :: number
const NEAR_CLIP = RenderConfig.RenderNearClip :: number
const FAR_CLIP = RenderConfig.RenderFarClip :: number
const VIRTUAL_SUB_BIT = 0x80000000 :: number
const SUB_INDEX_MASK = 0x7FFFFFFF :: number
const ITEM_BUCKET_ENTITIES = 32 :: number

-- Buffers
const EmptySlice = buffer.create(0) :: buffer
local ItemRangeTags = buffer.create(4096) :: buffer

-- Tables --
const WriteCursors = table.create(MAX_WORKER_SLOTS, 0) :: { number }
const RotCounts = table.create(MAX_WORKER_SLOTS, 0) :: { number }
const RotWriteCursors = table.create(MAX_WORKER_SLOTS, 0) :: { number }

local WorkerItemOrganizer = {}

-- Local Functions --
local function EnsureTagCapacity(EntityCount: number): buffer
	const NeededBytes = EntityCount * 2 :: number
	if buffer.len(ItemRangeTags) >= NeededBytes then
		return ItemRangeTags
	end
	local NextCap = math.max(4096, buffer.len(ItemRangeTags)) :: number
	while NextCap < NeededBytes do
		NextCap *= 2
	end
	ItemRangeTags = buffer.create(NextCap)
	return ItemRangeTags
end

local function EnsureWorkerSliceCapacity(
	WorkerIdx: number, NeededCount: number, NeededRotCount: number, OutCaps: { number },
	OutPos: { buffer }, OutSize: { buffer }, OutDir: { buffer }, OutVis: { buffer }, OutProp: { buffer }
)
	if NeededCount <= 0 then
		OutDir[WorkerIdx] = EmptySlice
		if OutPos[WorkerIdx] == nil then
			OutPos[WorkerIdx], OutSize[WorkerIdx] = EmptySlice, EmptySlice
			OutVis[WorkerIdx], OutProp[WorkerIdx] = EmptySlice, EmptySlice
		end
		return
	end
	const Bucket = ITEM_BUCKET_ENTITIES * ((NeededCount + ITEM_BUCKET_ENTITIES - 1) // ITEM_BUCKET_ENTITIES) :: number
	const PrevCap = OutCaps[WorkerIdx] or 0 :: number
	if PrevCap < NeededCount or PrevCap > Bucket + ITEM_BUCKET_ENTITIES or OutPos[WorkerIdx] == nil then
		OutCaps[WorkerIdx] = Bucket
		OutPos[WorkerIdx] = buffer.create(Bucket * COMPONENT_STRIDE)
		OutSize[WorkerIdx] = buffer.create(Bucket * COMPONENT_STRIDE)
		OutVis[WorkerIdx] = buffer.create(Bucket * VISUAL_STRIDE)
		OutProp[WorkerIdx] = buffer.create(Bucket * PROPERTIES_STRIDE)
	end
	if NeededRotCount <= 0 then
		OutDir[WorkerIdx] = EmptySlice
		return
	end
	const RotBucket = ITEM_BUCKET_ENTITIES * ((NeededRotCount + ITEM_BUCKET_ENTITIES - 1) // ITEM_BUCKET_ENTITIES) :: number
	const NeededDirBytes = RotBucket * DIRECTION_STRIDE :: number
	const ExistingDir = OutDir[WorkerIdx]
	const ExistingLen = if ExistingDir ~= nil then buffer.len(ExistingDir) else 0 :: number
	if ExistingLen < NeededRotCount * DIRECTION_STRIDE or ExistingLen > NeededDirBytes + ITEM_BUCKET_ENTITIES * DIRECTION_STRIDE then
		OutDir[WorkerIdx] = buffer.create(NeededDirBytes)
	end
end

local function ResolveEntitySource(
	Slot: number, HasIndexed: boolean, SortedIds: buffer?,
	PosBuf: buffer, SizeBuf: buffer, SubPos: buffer?, SubSize: buffer?, SubParents: buffer?
): (buffer, buffer, number, number)
	if not HasIndexed or SortedIds == nil then
		return PosBuf, SizeBuf, Slot * COMPONENT_STRIDE, Slot
	end
	const Key = buffer.readu32(SortedIds, Slot * 4) :: number
	if SubPos ~= nil and SubSize ~= nil and SubParents ~= nil and bit32.btest(Key, VIRTUAL_SUB_BIT) then
		const SubIdx = bit32.band(Key, SUB_INDEX_MASK) - 1 :: number
		return SubPos, SubSize, SubIdx * COMPONENT_STRIDE, buffer.readu32(SubParents, SubIdx * 4)
	end
	return PosBuf, SizeBuf, Key * COMPONENT_STRIDE, Key
end

local function ComputeEntityScreenYRange(
	PosBuf: buffer, SizeBuf: buffer, DirBuf: buffer, CompOff: number, DirOff: number, IsAabb: boolean,
	CamPos: vector, CamUp: vector, CamLook: vector,
	ColX: vector?, ColY: vector?, ColZ: vector?, Focal: number, HalfH: number, EffectiveFarClip: number
): (number, number)
	const HX = buffer.readf32(SizeBuf, CompOff) * 0.5 :: number
	const HY = buffer.readf32(SizeBuf, CompOff + 4) * 0.5 :: number
	const HZ = buffer.readf32(SizeBuf, CompOff + 8) * 0.5 :: number
	if HX <= 0 or HY <= 0 or HZ <= 0 then
		return 1, 0
	end

	const Rel = vector.create(
		buffer.readf32(PosBuf, CompOff) - CamPos.x,
		buffer.readf32(PosBuf, CompOff + 4) - CamPos.y,
		buffer.readf32(PosBuf, CompOff + 8) - CamPos.z
	)
	const CenterZ = vector.dot(Rel, CamLook) :: number

	local ExtY: number, ExtZ: number
	if IsAabb then
		ExtY = math.abs(CamUp.x) * HX + math.abs(CamUp.y) * HY + math.abs(CamUp.z) * HZ
		ExtZ = math.abs(CamLook.x) * HX + math.abs(CamLook.y) * HY + math.abs(CamLook.z) * HZ
	else
		const RightX, UpY, LookZ =
			buffer.readf32(DirBuf, DirOff), buffer.readf32(DirBuf, DirOff + 16), buffer.readf32(DirBuf, DirOff + 32)
		if RightX == 1 and UpY == 1 and LookZ == -1 and ColX ~= nil and ColY ~= nil and ColZ ~= nil then
			ExtY = math.abs(ColX.y) * HX + math.abs(ColY.y) * HY + math.abs(ColZ.y) * HZ
			ExtZ = math.abs(ColX.z) * HX + math.abs(ColY.z) * HY + math.abs(ColZ.z) * HZ
		else
			const WR = vector.create(RightX, buffer.readf32(DirBuf, DirOff + 4), buffer.readf32(DirBuf, DirOff + 8)) * HX
			const WU = vector.create(buffer.readf32(DirBuf, DirOff + 12), UpY, buffer.readf32(DirBuf, DirOff + 20)) * HY
			const WL = vector.create(buffer.readf32(DirBuf, DirOff + 24), buffer.readf32(DirBuf, DirOff + 28), LookZ) * HZ
			ExtY = math.abs(vector.dot(WR, CamUp)) + math.abs(vector.dot(WU, CamUp)) + math.abs(vector.dot(WL, CamUp))
			ExtZ = math.abs(vector.dot(WR, CamLook)) + math.abs(vector.dot(WU, CamLook)) + math.abs(vector.dot(WL, CamLook))
		end
	end
	if ExtY == 0 and ExtZ == 0 then
		const FallbackRadius = HX + HY + HZ :: number
		ExtY, ExtZ = FallbackRadius, FallbackRadius
	end

	const MinZ, MaxZ = CenterZ - ExtZ, CenterZ + ExtZ
	if MaxZ < NEAR_CLIP or MinZ > EffectiveFarClip then
		return 1, 0
	end

	const CenterY = vector.dot(Rel, CamUp) :: number
	const ZNear = if MinZ > NEAR_CLIP then MinZ else NEAR_CLIP :: number
	const ZFar = math.max(ZNear, if MaxZ < EffectiveFarClip then MaxZ else EffectiveFarClip) :: number
	const YHi, YLo = CenterY + ExtY, CenterY - ExtY
	const MaxProjY = if YHi >= 0 then YHi / ZNear else YHi / ZFar :: number
	const MinProjY = if YLo <= 0 then YLo / ZNear else YLo / ZFar :: number
	return math.floor(-MaxProjY * Focal + HalfH) - 1, math.ceil(-MinProjY * Focal + HalfH) + 1
end

-- Functions --
-- ============================================================================
-- 1. PRE-PARALLEL BAND PARTITIONING & ITEM ORGANIZATION
-- ============================================================================

--[=[
	Partitions screen height `0 .. Height - 1` into tile-aligned worker Y-bands using
	older-frame per-row workload stored inside `RasterInfoBuffer`.
	@param Info RasterInfoBuffer.InfoBuffer -- Older-frame raster info buffer from `Rasterizer`.
	@param CumulativeWork buffer -- Scratch cumulative scanline work buffer (`Height * 4` bytes).
	@param RowToWorker buffer -- Output `u8` row-to-worker lookup table (`Height` bytes).
	@param TempDiff buffer -- Scratch `(Height + 1) * 4` byte difference buffer.
	@param Height number -- Active logical frame height in scanlines.
	@param WorkerCount number -- Active parallel worker Actor count.
	@param BandStarts { number } -- Output inclusive band start rows (`1 .. WorkerCount`).
	@param BandEnds { number } -- Output inclusive band end rows (`1 .. WorkerCount`).
	@param WorkerWeights { number }? -- Optional adaptive per-worker weights.
]=]
function WorkerItemOrganizer.PartitionBandsFromInfo(
	Info: RasterInfoBuffer.InfoBuffer, CumulativeWork: buffer, RowToWorker: buffer, TempDiff: buffer,
	Height: number, WorkerCount: number, BandStarts: { number }, BandEnds: { number }, WorkerWeights: { number }?
)
	const HasEmpirical = RasterInfoBuffer.WriteRowWorkDiff(Info, TempDiff, Height)
	WorkerPartitionHelper.PartitionWorkerBands(
		TempDiff, CumulativeWork, RowToWorker, Height, WorkerCount, BandStarts, BandEnds,
		if HasEmpirical then nil else WorkerWeights, nil, nil, false, HasEmpirical
	)
end

--[=[
	Sorts and packs visible entities (preserving front-to-back order) into per-worker ECS slices
	for every worker Y-band overlapping each entity's conservative projected vertical span.
	@param WorkerCount number -- Active parallel worker Actor count.
	@param Storage EcsTypes.EcsStorageTable -- Source ECS storage table.
	@param EntityCount number -- Number of visible entities to organize.
	@param SortedIds buffer? -- Optional front-to-back `u32` entity key buffer from `ViewCulling`.
	@param SubScratch any? -- Optional virtual subdivision scratch table from `ViewCulling`.
	@param Cam any -- Active `CameraFrame`.
	@param RowToWorker buffer -- `u8` scanline-to-worker map (`0 .. ActiveHeight - 1`).
	@param ActiveHeight number -- Active logical frame height in scanlines.
	@param OutCounts { number } -- Output per-worker item counts (`1 .. WorkerCount`).
	@param OutCaps { number } -- Reusable per-worker slice capacities (`1 .. WorkerCount`).
	@param OutPos { buffer } -- Output per-worker position slices.
	@param OutSize { buffer } -- Output per-worker size slices.
	@param OutDir { buffer } -- Output per-worker direction slices.
	@param OutVis { buffer } -- Output per-worker visual slices.
	@param OutProp { buffer } -- Output per-worker settings slices.
	@return number -- Total worker count organized.
]=]
function WorkerItemOrganizer.OrganizeItems(
	WorkerCount: number, Storage: EcsTypes.EcsStorageTable, EntityCount: number, SortedIds: buffer?, SubScratch: any?,
	Cam: any, RowToWorker: buffer, ActiveHeight: number, OutCounts: { number }, OutCaps: { number },
	OutPos: { buffer }, OutSize: { buffer }, OutDir: { buffer }, OutVis: { buffer }, OutProp: { buffer }
): number
	for w = 1, WorkerCount do OutCounts[w], RotCounts[w] = 0, 0 end
	if WorkerCount <= 0 or EntityCount <= 0 or ActiveHeight <= 0 then
		for w = 1, WorkerCount do EnsureWorkerSliceCapacity(w, 0, 0, OutCaps, OutPos, OutSize, OutDir, OutVis, OutProp) end
		return WorkerCount
	end

	const Tags = EnsureTagCapacity(EntityCount)
	const MaxRow = math.min(ActiveHeight - 1, buffer.len(RowToWorker) - 1) :: number
	const PosBuf, SizeBuf, DirBuf = Storage.Position, Storage.Size, Storage.Direction
	const VisBuf, PropBuf = Storage.Visual, Storage.Settings
	const MaxMetaSlots = (buffer.len(PropBuf) // PROPERTIES_STRIDE) :: number
	const HasIndexed = (SortedIds ~= nil and SubScratch ~= nil) :: boolean
	const SubPos: buffer? = if HasIndexed then SubScratch.SubPositions else nil
	const SubSize: buffer? = if HasIndexed then SubScratch.SubSizes else nil
	const SubParents: buffer? = if HasIndexed then SubScratch.SubParentIdxs else nil
	const CamPos, CamUp, CamLook = Cam.Pos :: vector, Cam.Up :: vector, Cam.Look :: vector
	const ColX, ColY, ColZ = Cam.CamColX :: vector?, Cam.CamColY :: vector?, Cam.CamColZ :: vector?
	const Focal, HalfH = Cam.FocalLength :: number, Cam.HalfHeight :: number
	const EffectiveFarClip = if Cam.StageFarClip ~= nil and Cam.StageFarClip > NEAR_CLIP then Cam.StageFarClip else FAR_CLIP :: number
	const MaxPerWorker = if Cam.MaxEntitiesPerWorker ~= nil and Cam.MaxEntitiesPerWorker > 0 then Cam.MaxEntitiesPerWorker else 0 :: number

	for Slot = 0, EntityCount - 1 do
		const SrcPosBuf, SrcSizeBuf, SrcComp, MetaIdx =
			ResolveEntitySource(Slot, HasIndexed, SortedIds, PosBuf, SizeBuf, SubPos, SubSize, SubParents)
		const TagOff = Slot * 2 :: number
		if
			MetaIdx < 0
			or MetaIdx >= MaxMetaSlots
			or SrcComp + COMPONENT_STRIDE > buffer.len(SrcPosBuf)
		then
			buffer.writeu16(Tags, TagOff, 0)
			continue
		end
		const PropReg = buffer.readu32(PropBuf, MetaIdx * PROPERTIES_STRIDE) :: number
		if bit32.band(PropReg, RENDER_MASK) ~= RENDER_MASK then
			buffer.writeu16(Tags, TagOff, 0)
			continue
		end
		if
			bit32.band(bit32.rshift(PropReg, SHAPE_ID_SHIFT), MAX_SHAPE_ID) == 0
			and bit32.band(bit32.rshift(PropReg, FACE_MASK_SHIFT), ALL_FACES_MASK) == 0
		then
			buffer.writeu16(Tags, TagOff, 0)
			continue
		end
		const IsAabb = bit32.btest(PropReg, IS_AABB_MASK) :: boolean
		const MinSY: number, MaxSY: number = ComputeEntityScreenYRange(
			SrcPosBuf, SrcSizeBuf, DirBuf, SrcComp, MetaIdx * DIRECTION_STRIDE, IsAabb,
			CamPos, CamUp, CamLook, ColX, ColY, ColZ, Focal, HalfH, EffectiveFarClip
		)
		const MinY = if MinSY > 0 then MinSY else 0 :: number
		const MaxY = if MaxSY < MaxRow then MaxSY else MaxRow :: number
		const FirstOddY = bit32.bor(MinY, 1) :: number
		const LastOddY = if bit32.band(MaxY, 1) == 1 then MaxY else MaxY - 1 :: number
		if FirstOddY > LastOddY then
			buffer.writeu16(Tags, TagOff, 0)
			continue
		end

		const FirstW, LastW = buffer.readu8(RowToWorker, FirstOddY), buffer.readu8(RowToWorker, LastOddY)
		if FirstW == 0 or LastW < FirstW then
			buffer.writeu16(Tags, TagOff, 0)
			continue
		end

		local Accepted = false :: boolean
		for w = FirstW, LastW do
			if MaxPerWorker == 0 or OutCounts[w] < MaxPerWorker then
				OutCounts[w] += 1
				if not IsAabb then
					RotCounts[w] += 1
				end
				Accepted = true
			end
		end
		buffer.writeu16(Tags, TagOff, if Accepted then bit32.bor(FirstW, bit32.lshift(LastW, 8)) else 0)
	end

	for w = 1, WorkerCount do
		WriteCursors[w], RotWriteCursors[w] = 0, 0
		EnsureWorkerSliceCapacity(w, OutCounts[w], RotCounts[w], OutCaps, OutPos, OutSize, OutDir, OutVis, OutProp)
	end

	for Slot = 0, EntityCount - 1 do
		const Tag = buffer.readu16(Tags, Slot * 2) :: number
		if Tag == 0 then continue end
		const FirstW, LastW = bit32.band(Tag, 0xFF), bit32.rshift(Tag, 8)
		const SrcPosBuf, SrcSizeBuf, SrcComp, MetaIdx =
			ResolveEntitySource(Slot, HasIndexed, SortedIds, PosBuf, SizeBuf, SubPos, SubSize, SubParents)

		const PX, PY, PZ = buffer.readu32(SrcPosBuf, SrcComp), buffer.readu32(SrcPosBuf, SrcComp + 4), buffer.readu32(SrcPosBuf, SrcComp + 8)
		const SX, SY, SZ = buffer.readu32(SrcSizeBuf, SrcComp), buffer.readu32(SrcSizeBuf, SrcComp + 4), buffer.readu32(SrcSizeBuf, SrcComp + 8)
		const SrcDirOff, Meta4 = MetaIdx * DIRECTION_STRIDE, MetaIdx * 4
		const VisU32, PropU32 = buffer.readu32(VisBuf, Meta4), buffer.readu32(PropBuf, Meta4)
		const IsRotated = not bit32.btest(PropU32, IS_AABB_MASK) :: boolean

		for w = FirstW, LastW do
			const LocalSlot = WriteCursors[w] :: number
			if LocalSlot >= OutCounts[w] then continue end
			WriteCursors[w] = LocalSlot + 1
			const DstComp, Dst4 = LocalSlot * COMPONENT_STRIDE, LocalSlot * 4
			const DstPos, DstSize = OutPos[w], OutSize[w]
			buffer.writeu32(DstPos, DstComp, PX); buffer.writeu32(DstPos, DstComp + 4, PY); buffer.writeu32(DstPos, DstComp + 8, PZ)
			buffer.writeu32(DstSize, DstComp, SX); buffer.writeu32(DstSize, DstComp + 4, SY); buffer.writeu32(DstSize, DstComp + 8, SZ)
			buffer.writeu32(OutVis[w], Dst4, VisU32)
			buffer.writeu32(OutProp[w], Dst4, PropU32)
			if IsRotated then
				const RotSlot = RotWriteCursors[w] :: number
				RotWriteCursors[w] = RotSlot + 1
				buffer.copy(OutDir[w], RotSlot * DIRECTION_STRIDE, DirBuf, SrcDirOff, DIRECTION_STRIDE)
			end
		end
	end

	return WorkerCount
end

return WorkerItemOrganizer
