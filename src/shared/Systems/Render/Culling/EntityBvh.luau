--!strict
--!optimize 2

--[=[
	@class EntityBvh
	ECS-coupled BVH spatial accelerator with `O(1)` dirty-version refits,
	32-byte `IsAabb` bounds/raycast fast paths, and sharded frustum culling.
]=]

-- Libraries --
const Bvh = require(script.Parent:WaitForChild("Bvh"))
const EcsConfigs = require(script.Parent.Parent.Parent.Parent:WaitForChild("Configs"):WaitForChild("EcsConfigs"))
const EcsTypes = require(script.Parent.Parent.Parent.Parent:WaitForChild("Types"):WaitForChild("EcsTypes"))
const SettingsComponent = require(script.Parent.Parent.Parent:WaitForChild("Ecs"))

-- Configs --
const POSITION_STRIDE, SIZE_STRIDE = EcsConfigs.PositionStride :: number, EcsConfigs.SizeStride :: number
const DIRECTION_STRIDE, SETTINGS_STRIDE = EcsConfigs.DirectionStride :: number, EcsConfigs.SettingsStride :: number
const VISUAL_STRIDE = EcsConfigs.VisualStride :: number
const RENDER_MASK = SettingsComponent.RenderMask :: number
const IS_AABB_MASK = SettingsComponent.IsAabbMask :: number
const BOUNDS_PADDING, SIGNATURE_MOD = 1e-3 :: number, 2147483629 :: number
const MIN_CAPACITY, COST_CHECK_INTERVAL = 16 :: number, 16 :: number

export type PackedStorage = {
	Position: buffer, Size: buffer, Direction: buffer, Visual: buffer, Settings: buffer,
}

export type EntityBvh = {
	Tree: Bvh.Tree, Visible: buffer, Packed: PackedStorage,
	Capacity: number, PackedCapacity: number, EntityMetaCap: number,
	SlotByEntity: buffer, SyncedVersions: buffer,
	LastStorage: EcsTypes.EcsStorageTable?, LastMutationRevision: number, LastEntityCount: number,
	RefitCount: number, Signature: number,
}

-- Tables --
const RayInput: Bvh.Ray = { Origin = vector.zero, Direction = vector.zero }
const RayCtx = {
	Position = buffer.create(0), Size = buffer.create(0), Direction = buffer.create(0), Settings = buffer.create(0),
	OriginX = 0, OriginY = 0, OriginZ = 0, DirX = 0, DirY = 0, DirZ = 0, MinDist = 0, MaxDist = 0,
}

local EntityBvh = {}

-- Local Functions --
local function EntityBounds(
	PosBuf: buffer, SizeBuf: buffer, DirBuf: buffer, PropReg: number, Idx: number
): (number, number, number, number, number, number)
	const PosOff, SizeOff = Idx * POSITION_STRIDE, Idx * SIZE_STRIDE
	const HX, HY, HZ = buffer.readf32(SizeBuf, SizeOff) * 0.5, buffer.readf32(SizeBuf, SizeOff + 4) * 0.5, buffer.readf32(SizeBuf, SizeOff + 8) * 0.5
	const PX, PY, PZ = buffer.readf32(PosBuf, PosOff), buffer.readf32(PosBuf, PosOff + 4), buffer.readf32(PosBuf, PosOff + 8)
	if bit32.btest(PropReg, IS_AABB_MASK) then
		return PX - HX - BOUNDS_PADDING, PY - HY - BOUNDS_PADDING, PZ - HZ - BOUNDS_PADDING,
			PX + HX + BOUNDS_PADDING, PY + HY + BOUNDS_PADDING, PZ + HZ + BOUNDS_PADDING
	end
	const DirOff = Idx * DIRECTION_STRIDE
	const ReachX = math.abs(buffer.readf32(DirBuf, DirOff)) * HX + math.abs(buffer.readf32(DirBuf, DirOff + 12)) * HY + math.abs(buffer.readf32(DirBuf, DirOff + 24)) * HZ
	const ReachY = math.abs(buffer.readf32(DirBuf, DirOff + 4)) * HX + math.abs(buffer.readf32(DirBuf, DirOff + 16)) * HY + math.abs(buffer.readf32(DirBuf, DirOff + 28)) * HZ
	const ReachZ = math.abs(buffer.readf32(DirBuf, DirOff + 8)) * HX + math.abs(buffer.readf32(DirBuf, DirOff + 20)) * HY + math.abs(buffer.readf32(DirBuf, DirOff + 32)) * HZ
	return PX - ReachX - BOUNDS_PADDING, PY - ReachY - BOUNDS_PADDING, PZ - ReachZ - BOUNDS_PADDING,
		PX + ReachX + BOUNDS_PADDING, PY + ReachY + BOUNDS_PADDING, PZ + ReachZ + BOUNDS_PADDING
end

local function CreatePacked(Capacity: number): PackedStorage
	return {
		Position = buffer.create(Capacity * POSITION_STRIDE), Size = buffer.create(Capacity * POSITION_STRIDE),
		Direction = buffer.create(Capacity * DIRECTION_STRIDE), Visual = buffer.create(Capacity * VISUAL_STRIDE),
		Settings = buffer.create(Capacity * SETTINGS_STRIDE),
	}
end

local function EnsureEntityMeta(Obj: EntityBvh, Needed: number)
	if Needed <= Obj.EntityMetaCap then return end
	const NextCap = math.max(MIN_CAPACITY, Needed * 2) :: number
	Obj.SlotByEntity = buffer.create(NextCap * 4)
	buffer.fill(Obj.SlotByEntity, 0, 0xFF, NextCap * 4)
	Obj.SyncedVersions, Obj.EntityMetaCap = buffer.create(NextCap * 4), NextCap
end

local function SyncSlotAndVersionMaps(Obj: EntityBvh, Storage: EcsTypes.EcsStorageTable, Count: number)
	const SlotByEntity, Tree = Obj.SlotByEntity, Obj.Tree
	if Count > 0 then
		buffer.fill(SlotByEntity, 0, 0xFF, Count * 4)
		if Storage.VersionBuffer ~= nil then
			buffer.copy(Obj.SyncedVersions, 0, Storage.VersionBuffer, 0, Count * 4)
		end
	end
	for Slot = 0, Tree.ItemCount - 1 do
		buffer.writei32(SlotByEntity, Bvh.GetItemId(Tree, Slot) * 4, Slot)
	end
end

local function RebuildFullTree(Obj: EntityBvh, Storage: EcsTypes.EcsStorageTable, Count: number)
	const Settings, PosBuf, SizeBuf, DirBuf = Storage.Settings, Storage.Position, Storage.Size, Storage.Direction
	local Renderable, Signature = 0, 0
	for Idx = 0, Count - 1 do
		if bit32.band(buffer.readu32(Settings, Idx * SETTINGS_STRIDE), RENDER_MASK) == RENDER_MASK then
			Renderable += 1
			Signature = (Signature * 31 + Idx + 1) % SIGNATURE_MOD
		end
	end
	Signature = (Signature * 31 + Renderable) % SIGNATURE_MOD
	if Renderable > Obj.Capacity then
		const NewCapacity = math.max(Renderable, Obj.Capacity * 2) :: number
		Obj.Tree, Obj.Visible, Obj.Capacity = Bvh.new(NewCapacity), buffer.create(NewCapacity * 4), NewCapacity
	end

	const Tree = Obj.Tree
	Bvh.Clear(Tree)
	for Idx = 0, Count - 1 do
		const PropReg = buffer.readu32(Settings, Idx * SETTINGS_STRIDE)
		if bit32.band(PropReg, RENDER_MASK) == RENDER_MASK then
			Bvh.AddItem(Tree, Idx, EntityBounds(PosBuf, SizeBuf, DirBuf, PropReg, Idx))
		end
	end
	Bvh.Build(Tree)
	SyncSlotAndVersionMaps(Obj, Storage, Count)
	Obj.Signature, Obj.LastStorage, Obj.LastEntityCount, Obj.RefitCount = Signature, Storage, Count, 0
	Obj.LastMutationRevision = if Storage.MutationRevision ~= nil then Storage.MutationRevision else -1
end

local function SlabAxis(O: number, D: number, H: number, TMin: number, TMax: number): (number, number)
	if math.abs(D) < 1e-9 then
		return if math.abs(O) > H then math.huge else TMin, if math.abs(O) > H then -math.huge else TMax
	end
	const Inv = 1 / D :: number
	local T1, T2 = (-H - O) * Inv, (H - O) * Inv
	if T1 > T2 then T1, T2 = T2, T1 end
	return math.max(TMin, T1), math.min(TMax, T2)
end

local function VisitEntity(Idx: number, _EnterDist: number): number?
	const PosOff, SizeOff = Idx * POSITION_STRIDE, Idx * SIZE_STRIDE
	const PosBuf, SizeBuf = RayCtx.Position, RayCtx.Size
	const RelX, RelY, RelZ = RayCtx.OriginX - buffer.readf32(PosBuf, PosOff), RayCtx.OriginY - buffer.readf32(PosBuf, PosOff + 4), RayCtx.OriginZ - buffer.readf32(PosBuf, PosOff + 8)
	local TMin, TMax = -math.huge, math.huge
	if bit32.btest(buffer.readu32(RayCtx.Settings, Idx * SETTINGS_STRIDE), IS_AABB_MASK) then
		TMin, TMax = SlabAxis(RelX, RayCtx.DirX, buffer.readf32(SizeBuf, SizeOff) * 0.5, TMin, TMax)
		TMin, TMax = SlabAxis(RelY, RayCtx.DirY, buffer.readf32(SizeBuf, SizeOff + 4) * 0.5, TMin, TMax)
		TMin, TMax = SlabAxis(RelZ, RayCtx.DirZ, buffer.readf32(SizeBuf, SizeOff + 8) * 0.5, TMin, TMax)
	else
		const DirBuf, DirOff = RayCtx.Direction, Idx * DIRECTION_STRIDE
		const RX, RY, RZ = buffer.readf32(DirBuf, DirOff), buffer.readf32(DirBuf, DirOff + 4), buffer.readf32(DirBuf, DirOff + 8)
		const UX, UY, UZ = buffer.readf32(DirBuf, DirOff + 12), buffer.readf32(DirBuf, DirOff + 16), buffer.readf32(DirBuf, DirOff + 20)
		const LX, LY, LZ = buffer.readf32(DirBuf, DirOff + 24), buffer.readf32(DirBuf, DirOff + 28), buffer.readf32(DirBuf, DirOff + 32)
		TMin, TMax = SlabAxis(RelX * RX + RelY * RY + RelZ * RZ, RayCtx.DirX * RX + RayCtx.DirY * RY + RayCtx.DirZ * RZ, buffer.readf32(SizeBuf, SizeOff) * 0.5, TMin, TMax)
		TMin, TMax = SlabAxis(RelX * UX + RelY * UY + RelZ * UZ, RayCtx.DirX * UX + RayCtx.DirY * UY + RayCtx.DirZ * UZ, buffer.readf32(SizeBuf, SizeOff + 4) * 0.5, TMin, TMax)
		TMin, TMax = SlabAxis(RelX * LX + RelY * LY + RelZ * LZ, RayCtx.DirX * LX + RayCtx.DirY * LY + RayCtx.DirZ * LZ, buffer.readf32(SizeBuf, SizeOff + 8) * 0.5, TMin, TMax)
	end
	if TMin > TMax or TMin < RayCtx.MinDist or TMin > RayCtx.MaxDist then return nil end
	return TMin
end

-- Functions --
-- ============================================================================
-- 1. ENTITY BVH LIFECYCLE, CULLING & RAYCASTING
-- ============================================================================

--[=[
	Ensures `Obj.Packed` can store at least `Needed` entities.
	@param Obj EntityBvh -- Entity BVH accelerator.
	@param Needed number -- Minimum required packed entity capacity.
	@return PackedStorage -- Active packed storage tables.
]=]
function EntityBvh.EnsurePackedCapacity(Obj: EntityBvh, Needed: number): PackedStorage
	if Needed <= Obj.PackedCapacity then return Obj.Packed end
	const NewCap = math.max(Needed, Obj.PackedCapacity * 2) :: number
	Obj.Packed, Obj.PackedCapacity = CreatePacked(NewCap), NewCap
	return Obj.Packed
end

--[=[
	Allocates a reusable `EntityBvh` spatial accelerator.
	@param Capacity number -- Initial entity capacity.
	@return EntityBvh -- Preallocated EntityBvh instance.
]=]
function EntityBvh.new(Capacity: number): EntityBvh
	const Size = math.max(Capacity, MIN_CAPACITY) :: number
	const SlotMap = buffer.create(Size * 4)
	buffer.fill(SlotMap, 0, 0xFF, Size * 4)
	const Empty = buffer.create(0)
	return {
		Tree = Bvh.new(Size), Visible = buffer.create(Size * 4),
		Packed = { Position = Empty, Size = Empty, Direction = Empty, Visual = Empty, Settings = Empty },
		Capacity = Size, PackedCapacity = 0, EntityMetaCap = Size,
		SlotByEntity = SlotMap, SyncedVersions = buffer.create(Size * 4),
		LastStorage = nil, LastMutationRevision = -1, LastEntityCount = -1, RefitCount = 0, Signature = -1,
	}
end

--[=[
	Synchronizes `Obj` with `Storage`, returning `"Clean"`, `"Refit"`, or `"Rebuilt"`.
	@param Obj EntityBvh -- Entity BVH accelerator.
	@param Storage EcsTypes.EcsStorageTable -- Source ECS storage buffers.
	@param EntityCount number -- Active entity slot count.
	@return string -- Sync outcome (`"Clean"`, `"Refit"`, or `"Rebuilt"`).
]=]
function EntityBvh.Update(Obj: EntityBvh, Storage: EcsTypes.EcsStorageTable, EntityCount: number): string
	const Settings = Storage.Settings
	const Count = math.clamp(EntityCount, 0, buffer.len(Settings) // SETTINGS_STRIDE) :: number
	const Rev = Storage.MutationRevision
	if Obj.LastStorage == Storage and Rev ~= nil and Rev == Obj.LastMutationRevision and Count == Obj.LastEntityCount and Obj.Signature >= 0 then
		return "Clean"
	end

	EnsureEntityMeta(Obj, Count)
	const VerBuf = Storage.VersionBuffer :: buffer?
	if Obj.LastStorage ~= Storage or Count ~= Obj.LastEntityCount or Obj.Signature < 0 or VerBuf == nil then
		RebuildFullTree(Obj, Storage, Count)
		return "Rebuilt"
	end

	const PosBuf, SizeBuf, DirBuf = Storage.Position, Storage.Size, Storage.Direction
	const Tree, SlotByEntity, SyncedVersions = Obj.Tree, Obj.SlotByEntity, Obj.SyncedVersions
	local DirtySlots = 0 :: number
	for Idx = 0, Count - 1 do
		const Off4 = Idx * 4 :: number
		const CurVer = buffer.readu32(VerBuf, Off4) :: number
		if CurVer == buffer.readu32(SyncedVersions, Off4) then continue end
		const PropReg = buffer.readu32(Settings, Idx * SETTINGS_STRIDE)
		const IsRenderable = bit32.band(PropReg, RENDER_MASK) == RENDER_MASK
		const Slot = buffer.readi32(SlotByEntity, Off4) :: number
		if IsRenderable ~= (Slot >= 0) then
			RebuildFullTree(Obj, Storage, Count)
			return "Rebuilt"
		end
		if IsRenderable then
			Bvh.SetItemBounds(Tree, Slot, EntityBounds(PosBuf, SizeBuf, DirBuf, PropReg, Idx))
			DirtySlots += 1
		end
		buffer.writeu32(SyncedVersions, Off4, CurVer)
	end

	Obj.LastMutationRevision = if Rev ~= nil then Rev else -1
	if DirtySlots == 0 then return "Clean" end
	Obj.RefitCount += 1
	const CheckCost = (Obj.RefitCount % COST_CHECK_INTERVAL == 0) :: boolean
	Bvh.Refit(Tree, not CheckCost)
	if CheckCost and Bvh.ShouldRebuild(Tree) then
		Bvh.Build(Tree)
		SyncSlotAndVersionMaps(Obj, Storage, Count)
		return "Rebuilt"
	end
	return "Refit"
end

--[=[
	Populates `Obj.Visible` with 0-based entity indices inside `Cam`,
	optionally partitioned across `(ShardIdx, ShardCount)` for parallel multi-Actor culling.
	@param Obj EntityBvh -- Entity BVH accelerator.
	@param Cam Bvh.Frustum -- Camera frustum descriptor.
	@param ShardIdx number? -- Optional 1-based shard index for parallel culling.
	@param ShardCount number? -- Optional total shard count for parallel culling.
	@return number -- Number of visible entity indices written to `Obj.Visible`.
]=]
function EntityBvh.Cull(
	Obj: EntityBvh,
	Cam: Bvh.Frustum,
	ShardIdx: number?,
	ShardCount: number?,
	RootNodes: buffer?,
	RootCount: number?,
	RootMask: number?
): number
	return Bvh.QueryFrustum(Obj.Tree, Cam, Obj.Visible, Obj.Capacity, ShardIdx, ShardCount, RootNodes, RootCount, RootMask)
end

--[=[
	Populates `Out` with 0-based entity indices whose AABB intersects `(Center, Radius)`,
	independent of camera look direction.
	@param Obj EntityBvh -- Entity BVH accelerator.
	@param Center vector -- Query sphere center in world space.
	@param Radius number -- Query sphere radius.
	@param Out buffer -- Output `u32` buffer for matching entity indices.
	@param MaxOut number -- Maximum entity indices to write into `Out`.
	@param ShardIdx number? -- Optional 1-based shard index.
	@param ShardCount number? -- Optional total shard count.
	@return number -- Number of matching entity indices written to `Out`.
]=]
function EntityBvh.QueryRadius(
	Obj: EntityBvh,
	Center: vector,
	Radius: number,
	Out: buffer,
	MaxOut: number,
	ShardIdx: number?,
	ShardCount: number?,
	RootNodes: buffer?,
	RootCount: number?,
	RootMask: number?
): number
	return Bvh.QueryRadius(
		Obj.Tree, Center.x, Center.y, Center.z, Radius, Out, MaxOut, ShardIdx, ShardCount, RootNodes, RootCount, RootMask
	)
end

--[=[
	Raycasts exact oriented bounding boxes across `Obj.Tree`.
	@param Obj EntityBvh -- Entity BVH accelerator.
	@param Storage EcsTypes.EcsStorageTable -- Source ECS storage buffers.
	@param Origin vector -- Ray origin in world space.
	@param Direction vector -- Normalized ray direction.
	@param MaxDist number -- Maximum ray distance.
	@param MinDist number? -- Optional minimum ray distance.
	@return number? -- Closest hit distance or `nil` if unhit.
]=]
function EntityBvh.Raycast(
	Obj: EntityBvh, Storage: EcsTypes.EcsStorageTable, Origin: vector, Direction: vector, MaxDist: number, MinDist: number?
): number?
	RayCtx.Position, RayCtx.Size, RayCtx.Direction, RayCtx.Settings =
		Storage.Position, Storage.Size, Storage.Direction, Storage.Settings
	RayCtx.OriginX, RayCtx.OriginY, RayCtx.OriginZ = Origin.x, Origin.y, Origin.z
	RayCtx.DirX, RayCtx.DirY, RayCtx.DirZ = Direction.x, Direction.y, Direction.z
	RayCtx.MinDist, RayCtx.MaxDist = MinDist or 0, MaxDist
	RayInput.Origin, RayInput.Direction = Origin, Direction
	return Bvh.Raycast(Obj.Tree, RayInput, MaxDist, VisitEntity)
end

return EntityBvh
