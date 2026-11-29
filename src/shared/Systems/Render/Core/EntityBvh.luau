--!strict
--!native
--!optimize 2

--[=[
	@class EntityBvh
	Maintains a refittable/rebuildable SAH BVH over renderable ECS entities,
	providing frustum culling, packed front-end storage, and OBB raycasts for
	Shadows and SkyOcclusion.
]=]

const Bvh = require(script.Parent:WaitForChild("Bvh"))
const EcsConfigs = require(script.Parent.Parent.Parent.Parent:WaitForChild("Configs"):WaitForChild("EcsConfigs"))
const EcsTypes = require(script.Parent.Parent.Parent.Parent:WaitForChild("Types"):WaitForChild("EcsTypes"))
const SettingsComponent = require(script.Parent.Parent.Parent:WaitForChild("Ecs"))

const POSITION_STRIDE = EcsConfigs.PositionStride :: number
const SIZE_STRIDE = EcsConfigs.SizeStride :: number
const DIRECTION_STRIDE = EcsConfigs.DirectionStride :: number
const SETTINGS_STRIDE = EcsConfigs.SettingsStride :: number
const VISUAL_STRIDE = EcsConfigs.VisualStride :: number
const RENDER_MASK = SettingsComponent.RenderMask :: number

const BOUNDS_PADDING = 1e-3 :: number
const SIGNATURE_MOD = 2147483629 :: number
const MIN_CAPACITY = 16 :: number

export type PackedStorage = {
	Position: buffer,
	Size: buffer,
	Direction: buffer,
	Visual: buffer,
	Settings: buffer,
}

export type EntityBvh = {
	Tree: Bvh.Tree,
	Visible: buffer,
	Packed: PackedStorage,
	Capacity: number,
	PackedCapacity: number,
	Signature: number,
}

local EntityBvh = {}

local function entityBounds(
	PosBuf: buffer,
	SizeBuf: buffer,
	DirBuf: buffer,
	Idx: number
): (number, number, number, number, number, number)
	const PosOff = Idx * POSITION_STRIDE :: number
	const SizeOff = Idx * SIZE_STRIDE :: number
	const DirOff = Idx * DIRECTION_STRIDE :: number

	const HX = buffer.readf32(SizeBuf, SizeOff) * 0.5 :: number
	const HY = buffer.readf32(SizeBuf, SizeOff + 4) * 0.5 :: number
	const HZ = buffer.readf32(SizeBuf, SizeOff + 8) * 0.5 :: number

	const ReachX = math.abs(buffer.readf32(DirBuf, DirOff)) * HX
		+ math.abs(buffer.readf32(DirBuf, DirOff + 12)) * HY
		+ math.abs(buffer.readf32(DirBuf, DirOff + 24)) * HZ :: number
	const ReachY = math.abs(buffer.readf32(DirBuf, DirOff + 4)) * HX
		+ math.abs(buffer.readf32(DirBuf, DirOff + 16)) * HY
		+ math.abs(buffer.readf32(DirBuf, DirOff + 28)) * HZ :: number
	const ReachZ = math.abs(buffer.readf32(DirBuf, DirOff + 8)) * HX
		+ math.abs(buffer.readf32(DirBuf, DirOff + 20)) * HY
		+ math.abs(buffer.readf32(DirBuf, DirOff + 32)) * HZ :: number

	const PX = buffer.readf32(PosBuf, PosOff) :: number
	const PY = buffer.readf32(PosBuf, PosOff + 4) :: number
	const PZ = buffer.readf32(PosBuf, PosOff + 8) :: number

	return PX - ReachX - BOUNDS_PADDING, PY - ReachY - BOUNDS_PADDING, PZ - ReachZ - BOUNDS_PADDING,
		PX + ReachX + BOUNDS_PADDING, PY + ReachY + BOUNDS_PADDING, PZ + ReachZ + BOUNDS_PADDING
end

local function createPacked(Capacity: number): PackedStorage
	return {
		Position = buffer.create(Capacity * POSITION_STRIDE),
		Size = buffer.create(Capacity * POSITION_STRIDE),
		Direction = buffer.create(Capacity * DIRECTION_STRIDE),
		Visual = buffer.create(Capacity * VISUAL_STRIDE),
		Settings = buffer.create(Capacity * SETTINGS_STRIDE),
	}
end

function EntityBvh.EnsurePackedCapacity(Obj: EntityBvh, Needed: number): PackedStorage
	if Needed <= Obj.PackedCapacity then
		return Obj.Packed
	end
	const NewCap = math.max(Needed, Obj.PackedCapacity * 2) :: number
	Obj.Packed = createPacked(NewCap)
	Obj.PackedCapacity = NewCap
	return Obj.Packed
end

local function growTo(Obj: EntityBvh, Needed: number)
	if Needed <= Obj.Capacity then
		return
	end
	const NewCapacity = math.max(Needed, Obj.Capacity * 2) :: number
	Obj.Tree = Bvh.new(NewCapacity)
	Obj.Visible = buffer.create(NewCapacity * 4)
	Obj.Capacity = NewCapacity
	EntityBvh.EnsurePackedCapacity(Obj, NewCapacity)
end

function EntityBvh.new(Capacity: number): EntityBvh
	const Size = math.max(Capacity, MIN_CAPACITY) :: number
	return {
		Tree = Bvh.new(Size),
		Visible = buffer.create(Size * 4),
		Packed = createPacked(Size),
		Capacity = Size,
		PackedCapacity = Size,
		Signature = -1,
	}
end

function EntityBvh.Update(Obj: EntityBvh, Storage: EcsTypes.EcsStorageTable, EntityCount: number): string
	const Settings = Storage.Settings
	const Count = math.clamp(EntityCount, 0, buffer.len(Settings) // SETTINGS_STRIDE) :: number

	local Renderable = 0 :: number
	local Signature = 0 :: number
	for Idx = 0, Count - 1 do
		const Props = buffer.readu32(Settings, Idx * SETTINGS_STRIDE) :: number
		if bit32.band(Props, RENDER_MASK) == RENDER_MASK then
			Renderable += 1
			Signature = (Signature * 31 + Idx + 1) % SIGNATURE_MOD
		end
	end
	Signature = (Signature * 31 + Renderable) % SIGNATURE_MOD

	const PosBuf, SizeBuf, DirBuf = Storage.Position, Storage.Size, Storage.Direction

	if Signature ~= Obj.Signature or Obj.Tree.ItemCount ~= Renderable then
		growTo(Obj, Renderable)
		const Tree = Obj.Tree
		Bvh.Clear(Tree)
		for Idx = 0, Count - 1 do
			const Props = buffer.readu32(Settings, Idx * SETTINGS_STRIDE) :: number
			if bit32.band(Props, RENDER_MASK) == RENDER_MASK then
				Bvh.AddItem(Tree, Idx, entityBounds(PosBuf, SizeBuf, DirBuf, Idx))
			end
		end
		Bvh.Build(Tree)
		Obj.Signature = Signature
		return "Rebuilt"
	end

	const Tree = Obj.Tree
	for Slot = 0, Tree.ItemCount - 1 do
		const Idx = Bvh.GetItemId(Tree, Slot)
		Bvh.SetItemBounds(Tree, Slot, entityBounds(PosBuf, SizeBuf, DirBuf, Idx))
	end
	Bvh.Refit(Tree)

	if Bvh.ShouldRebuild(Tree) then
		Bvh.Build(Tree)
		return "Rebuilt"
	end
	return "Refit"
end

function EntityBvh.Cull(Obj: EntityBvh, Cam: Bvh.Frustum): number
	return Bvh.QueryFrustum(Obj.Tree, Cam, Obj.Visible, Obj.Capacity)
end

function EntityBvh.Pack(Obj: EntityBvh, Storage: EcsTypes.EcsStorageTable, Count: number): PackedStorage
	const Out = EntityBvh.EnsurePackedCapacity(Obj, Count)
	const Visible = Obj.Visible
	const SrcPos, SrcSize, SrcDir = Storage.Position, Storage.Size, Storage.Direction
	const SrcVis, SrcSet = Storage.Visual, Storage.Settings

	for K = 0, Count - 1 do
		const Idx = buffer.readu32(Visible, K * 4) :: number
		buffer.copy(Out.Position, K * POSITION_STRIDE, SrcPos, Idx * POSITION_STRIDE, POSITION_STRIDE)
		buffer.copy(Out.Size, K * POSITION_STRIDE, SrcSize, Idx * POSITION_STRIDE, POSITION_STRIDE)
		buffer.copy(Out.Direction, K * DIRECTION_STRIDE, SrcDir, Idx * DIRECTION_STRIDE, DIRECTION_STRIDE)
		buffer.copy(Out.Visual, K * VISUAL_STRIDE, SrcVis, Idx * VISUAL_STRIDE, VISUAL_STRIDE)
		buffer.copy(Out.Settings, K * SETTINGS_STRIDE, SrcSet, Idx * SETTINGS_STRIDE, SETTINGS_STRIDE)
	end
	return Out
end

const RayInput: Bvh.Ray = { Origin = vector.zero, Direction = vector.zero }
const RayCtx = {
	Position = buffer.create(0),
	Size = buffer.create(0),
	Direction = buffer.create(0),
	OriginX = 0, OriginY = 0, OriginZ = 0,
	DirX = 0, DirY = 0, DirZ = 0,
	MinDist = 0,
	MaxDist = 0,
}

local function slabAxis(O: number, D: number, H: number, TMin: number, TMax: number): (number, number)
	if math.abs(D) < 1e-9 then
		if math.abs(O) > H then
			return math.huge, -math.huge
		end
		return TMin, TMax
	end
	const Inv = 1 / D :: number
	local T1, T2 = (-H - O) * Inv, (H - O) * Inv
	if T1 > T2 then
		T1, T2 = T2, T1
	end
	return math.max(TMin, T1), math.min(TMax, T2)
end

local function visitEntity(Idx: number, _EnterDist: number): number?
	const PosOff = Idx * POSITION_STRIDE :: number
	const SizeOff = Idx * SIZE_STRIDE :: number
	const DirOff = Idx * DIRECTION_STRIDE :: number
	const DirBuf = RayCtx.Direction

	const RX, RY, RZ = buffer.readf32(DirBuf, DirOff), buffer.readf32(DirBuf, DirOff + 4), buffer.readf32(DirBuf, DirOff + 8)
	const UX, UY, UZ = buffer.readf32(DirBuf, DirOff + 12), buffer.readf32(DirBuf, DirOff + 16), buffer.readf32(DirBuf, DirOff + 20)
	const LX, LY, LZ = buffer.readf32(DirBuf, DirOff + 24), buffer.readf32(DirBuf, DirOff + 28), buffer.readf32(DirBuf, DirOff + 32)

	const PosBuf = RayCtx.Position
	const RelX = RayCtx.OriginX - buffer.readf32(PosBuf, PosOff) :: number
	const RelY = RayCtx.OriginY - buffer.readf32(PosBuf, PosOff + 4) :: number
	const RelZ = RayCtx.OriginZ - buffer.readf32(PosBuf, PosOff + 8) :: number

	const OX = RelX * RX + RelY * RY + RelZ * RZ :: number
	const OY = RelX * UX + RelY * UY + RelZ * UZ :: number
	const OZ = RelX * LX + RelY * LY + RelZ * LZ :: number
	const DX = RayCtx.DirX * RX + RayCtx.DirY * RY + RayCtx.DirZ * RZ :: number
	const DY = RayCtx.DirX * UX + RayCtx.DirY * UY + RayCtx.DirZ * UZ :: number
	const DZ = RayCtx.DirX * LX + RayCtx.DirY * LY + RayCtx.DirZ * LZ :: number

	const SizeBuf = RayCtx.Size
	const HX = buffer.readf32(SizeBuf, SizeOff) * 0.5 :: number
	const HY = buffer.readf32(SizeBuf, SizeOff + 4) * 0.5 :: number
	const HZ = buffer.readf32(SizeBuf, SizeOff + 8) * 0.5 :: number

	local TMin, TMax = -math.huge, math.huge
	TMin, TMax = slabAxis(OX, DX, HX, TMin, TMax)
	TMin, TMax = slabAxis(OY, DY, HY, TMin, TMax)
	TMin, TMax = slabAxis(OZ, DZ, HZ, TMin, TMax)

	if TMin > TMax or TMin < RayCtx.MinDist or TMin > RayCtx.MaxDist then
		return nil
	end
	return TMin
end

function EntityBvh.Raycast(
	Obj: EntityBvh,
	Storage: EcsTypes.EcsStorageTable,
	Origin: vector,
	Direction: vector,
	MaxDist: number,
	MinDist: number?
): number?
	RayCtx.Position, RayCtx.Size, RayCtx.Direction = Storage.Position, Storage.Size, Storage.Direction
	RayCtx.OriginX, RayCtx.OriginY, RayCtx.OriginZ = Origin.x, Origin.y, Origin.z
	RayCtx.DirX, RayCtx.DirY, RayCtx.DirZ = Direction.x, Direction.y, Direction.z
	RayCtx.MinDist = MinDist or 0
	RayCtx.MaxDist = MaxDist
	RayInput.Origin, RayInput.Direction = Origin, Direction
	return Bvh.Raycast(Obj.Tree, RayInput, MaxDist, visitEntity)
end

return EntityBvh
