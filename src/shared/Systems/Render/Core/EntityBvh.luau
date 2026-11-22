--!strict
--!native
--!optimize 2

--[=[
	@class EntityBvh
	Connects the ECS storage buffers to Bvh so the renderer only has to stage entities that are
	actually in front of the camera.

	Each frame, before staging:
	  EntityBvh.Update(Obj, Storage, EntityCount)  -- keeps the tree in sync with the entities
	  local Count = EntityBvh.Cull(Obj, CameraFrame)
	then loop over Obj.Visible[0 .. Count - 1] (u32 entity indices) instead of every entity.

	Entity indices come out roughly front to back. Staging in that order lets the tile rasterizer
	reject hidden triangles sooner.
]=]

-- Libraries --
-- these climb up from `script` on purpose, see the note in Bvh
-- Core -> Render -> Systems -> Shared
const Bvh = require(script.Parent:WaitForChild("Bvh"))
const EcsConfigs = require(script.Parent.Parent.Parent.Parent:WaitForChild("Configs"):WaitForChild("EcsConfigs"))
const EcsTypes = require(script.Parent.Parent.Parent.Parent:WaitForChild("Types"):WaitForChild("EcsTypes"))
const SettingsComponent = require(script.Parent.Parent.Parent:WaitForChild("Ecs"):WaitForChild("SettingsComponent"))

-- Configs --
const POSITION_STRIDE = EcsConfigs.PositionStride :: number
const SIZE_STRIDE = EcsConfigs.SizeStride :: number
const DIRECTION_STRIDE = EcsConfigs.DirectionStride :: number
const SETTINGS_STRIDE = EcsConfigs.SettingsStride :: number
const VISUAL_STRIDE = EcsConfigs.VisualStride :: number
const RENDER_MASK = SettingsComponent.RenderMask :: number

-- boxes get fattened a hair so thin flat things (planes, floors) never end up with zero thickness
const BOUNDS_PADDING = 1e-3

-- modulus for the rolling hash of "which entities are renderable", kept under 2^31 so the
-- multiply in Update stays exact in a double
const SIGNATURE_MOD = 2147483629

const MIN_CAPACITY = 16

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
	Signature: number,
}

local EntityBvh = {}

-- Local Functions --

-- World-space AABB of one entity's oriented box.
-- The direction buffer stores Right (0..11), Up (12..23) and Look (24..35). Each axis scaled by
-- the half size is one edge of the box, and the AABB's reach along world X is just the sum of
-- how far each edge points along X (absolute values), same for Y and Z.
local function entityBounds(
	PosBuf: buffer,
	SizeBuf: buffer,
	DirBuf: buffer,
	Idx: number
): (number, number, number, number, number, number)
	const PosOff = Idx * POSITION_STRIDE
	const SizeOff = Idx * SIZE_STRIDE
	const DirOff = Idx * DIRECTION_STRIDE

	const HX = buffer.readf32(SizeBuf, SizeOff) * 0.5
	const HY = buffer.readf32(SizeBuf, SizeOff + 4) * 0.5
	const HZ = buffer.readf32(SizeBuf, SizeOff + 8) * 0.5

	const ReachX = math.abs(buffer.readf32(DirBuf, DirOff)) * HX
		+ math.abs(buffer.readf32(DirBuf, DirOff + 12)) * HY
		+ math.abs(buffer.readf32(DirBuf, DirOff + 24)) * HZ
	const ReachY = math.abs(buffer.readf32(DirBuf, DirOff + 4)) * HX
		+ math.abs(buffer.readf32(DirBuf, DirOff + 16)) * HY
		+ math.abs(buffer.readf32(DirBuf, DirOff + 28)) * HZ
	const ReachZ = math.abs(buffer.readf32(DirBuf, DirOff + 8)) * HX
		+ math.abs(buffer.readf32(DirBuf, DirOff + 20)) * HY
		+ math.abs(buffer.readf32(DirBuf, DirOff + 32)) * HZ

	const PX = buffer.readf32(PosBuf, PosOff)
	const PY = buffer.readf32(PosBuf, PosOff + 4)
	const PZ = buffer.readf32(PosBuf, PosOff + 8)

	return PX - ReachX - BOUNDS_PADDING, PY - ReachY - BOUNDS_PADDING, PZ - ReachZ - BOUNDS_PADDING,
		PX + ReachX + BOUNDS_PADDING, PY + ReachY + BOUNDS_PADDING, PZ + ReachZ + BOUNDS_PADDING
end

-- Swaps in a bigger tree + visible buffer when there are more renderable entities than we planned for.
local function createPacked(Capacity: number): PackedStorage
	return {
		Position = buffer.create(Capacity * POSITION_STRIDE),
		Size = buffer.create(Capacity * POSITION_STRIDE),
		Direction = buffer.create(Capacity * DIRECTION_STRIDE),
		Visual = buffer.create(Capacity * VISUAL_STRIDE),
		Settings = buffer.create(Capacity * SETTINGS_STRIDE),
	}
end

local function growTo(Obj: EntityBvh, Needed: number)
	if Needed <= Obj.Capacity then
		return
	end
	const NewCapacity = math.max(Needed, Obj.Capacity * 2)
	Obj.Tree = Bvh.new(NewCapacity)
	Obj.Visible = buffer.create(NewCapacity * 4)
		Obj.Packed = createPacked(NewCapacity)
	Obj.Capacity = NewCapacity
end

-- Functions --

--[=[
	@param Capacity number -- how many renderable entities you expect, it grows by itself if you go over
]=]
function EntityBvh.new(Capacity: number): EntityBvh
	const Size = math.max(Capacity, MIN_CAPACITY)
	return {
		Tree = Bvh.new(Size),
		Visible = buffer.create(Size * 4),
				Packed = createPacked(Size),
		Capacity = Size,
		Signature = -1, -- never matches a real signature, so the first Update always builds
	}
end

--[=[
	Brings the tree up to date with the ECS. Call once per frame before Cull.

	If the set of renderable entities changed (spawn, despawn, render flag toggled) the tree is
	rebuilt. Otherwise the entities' boxes are re-read and the tree is just refit, and it only
	gets rebuilt anyway if the refits have made it too loose.
	@param Storage EcsTypes.EcsStorageTable
	@param EntityCount number -- high-water mark of entity slots in use (same number StageEntitiesDual gets)
	@return string -- "Rebuilt" or "Refit", handy for a debug overlay
]=]
function EntityBvh.Update(Obj: EntityBvh, Storage: EcsTypes.EcsStorageTable, EntityCount: number): string
	const Settings = Storage.Settings
	const Count = math.clamp(EntityCount, 0, buffer.len(Settings) // SETTINGS_STRIDE)

	-- quick pass over just the flags. we want to know if the *set* of drawn entities changed,
	-- and a rolling hash of their indices tells us without storing anything.
	local Renderable = 0
	local Signature = 0
	for Idx = 0, Count - 1 do
		const Props = buffer.readu32(Settings, Idx * SETTINGS_STRIDE)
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
			const Props = buffer.readu32(Settings, Idx * SETTINGS_STRIDE)
			if bit32.band(Props, RENDER_MASK) == RENDER_MASK then
				Bvh.AddItem(Tree, Idx, entityBounds(PosBuf, SizeBuf, DirBuf, Idx))
			end
		end
		Bvh.Build(Tree)
		Obj.Signature = Signature
		return "Rebuilt"
	end

	-- same entities as last time, they might just have moved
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

--[=[
	Fills `Obj.Visible` with the indices of every entity whose box touches the camera's view.
	@param Cam Bvh.Frustum -- the renderer's CameraFrame works as is
	@return number -- how many indices are in Obj.Visible
]=]
function EntityBvh.Cull(Obj: EntityBvh, Cam: Bvh.Frustum): number
	return Bvh.QueryFrustum(Obj.Tree, Cam, Obj.Visible, Obj.Capacity)
end

function EntityBvh.Pack(Obj: EntityBvh, Storage: EcsTypes.EcsStorageTable, Count: number): PackedStorage
	const Out, Visible = Obj.Packed, Obj.Visible
	const SrcPos, SrcSize, SrcDir = Storage.Position, Storage.Size, Storage.Direction
	const SrcVis, SrcSet = Storage.Visual, Storage.Settings

	for K = 0, Count - 1 do
		const Idx = buffer.readu32(Visible, K * 4)
		buffer.copy(Out.Position, K * POSITION_STRIDE, SrcPos, Idx * POSITION_STRIDE, POSITION_STRIDE)
		buffer.copy(Out.Size, K * POSITION_STRIDE, SrcSize, Idx * POSITION_STRIDE, POSITION_STRIDE)
		buffer.copy(Out.Direction, K * DIRECTION_STRIDE, SrcDir, Idx * DIRECTION_STRIDE, DIRECTION_STRIDE)
		buffer.copy(Out.Visual, K * VISUAL_STRIDE, SrcVis, Idx * VISUAL_STRIDE, VISUAL_STRIDE)
		buffer.copy(Out.Settings, K * SETTINGS_STRIDE, SrcSet, Idx * SETTINGS_STRIDE, SETTINGS_STRIDE)
	end
	return Out
end

-- Raycast
-- the visitor can't take extra arguments, so the ray and the buffers it reads live here.
-- everything is overwritten per call, nothing is allocated.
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

-- clips [TMin, TMax] against one slab of the box. a miss comes back as TMin > TMax.
local function slabAxis(O: number, D: number, H: number, TMin: number, TMax: number): (number, number)
	if math.abs(D) < 1e-9 then
		if math.abs(O) > H then
			return math.huge, -math.huge
		end
		return TMin, TMax
	end
	const Inv = 1 / D
	local T1, T2 = (-H - O) * Inv, (H - O) * Inv
	if T1 > T2 then
		T1, T2 = T2, T1
	end
	return math.max(TMin, T1), math.min(TMax, T2)
end

-- the real test for one entity: ray against its oriented box. returns the entry distance or nil.
-- boxes the ray starts inside (or that are behind it) are ignored, same as the near clip would do.
local function visitEntity(Idx: number, _EnterDist: number): number?
	const PosOff = Idx * POSITION_STRIDE
	const SizeOff = Idx * SIZE_STRIDE
	const DirOff = Idx * DIRECTION_STRIDE
	const DirBuf = RayCtx.Direction

	const RX, RY, RZ = buffer.readf32(DirBuf, DirOff), buffer.readf32(DirBuf, DirOff + 4), buffer.readf32(DirBuf, DirOff + 8)
	const UX, UY, UZ = buffer.readf32(DirBuf, DirOff + 12), buffer.readf32(DirBuf, DirOff + 16), buffer.readf32(DirBuf, DirOff + 20)
	const LX, LY, LZ = buffer.readf32(DirBuf, DirOff + 24), buffer.readf32(DirBuf, DirOff + 28), buffer.readf32(DirBuf, DirOff + 32)

	const PosBuf = RayCtx.Position
	const RelX = RayCtx.OriginX - buffer.readf32(PosBuf, PosOff)
	const RelY = RayCtx.OriginY - buffer.readf32(PosBuf, PosOff + 4)
	const RelZ = RayCtx.OriginZ - buffer.readf32(PosBuf, PosOff + 8)

	-- ray into the box's local space
	const OX = RelX * RX + RelY * RY + RelZ * RZ
	const OY = RelX * UX + RelY * UY + RelZ * UZ
	const OZ = RelX * LX + RelY * LY + RelZ * LZ
	const DX = RayCtx.DirX * RX + RayCtx.DirY * RY + RayCtx.DirZ * RZ
	const DY = RayCtx.DirX * UX + RayCtx.DirY * UY + RayCtx.DirZ * UZ
	const DZ = RayCtx.DirX * LX + RayCtx.DirY * LY + RayCtx.DirZ * LZ

	const SizeBuf = RayCtx.Size
	const HX = buffer.readf32(SizeBuf, SizeOff) * 0.5
	const HY = buffer.readf32(SizeBuf, SizeOff + 4) * 0.5
	const HZ = buffer.readf32(SizeBuf, SizeOff + 8) * 0.5

	local TMin, TMax = -math.huge, math.huge
	TMin, TMax = slabAxis(OX, DX, HX, TMin, TMax)
	TMin, TMax = slabAxis(OY, DY, HY, TMin, TMax)
	TMin, TMax = slabAxis(OZ, DZ, HZ, TMin, TMax)

	if TMin > TMax or TMin < RayCtx.MinDist or TMin > RayCtx.MaxDist then
		return nil
	end
	return TMin
end

--[=[
	Closest entity box the ray hits, tested against the real oriented box (not just the BVH's AABB).
	Call it after Update so the tree matches this frame's positions.
	@param Storage -- the ORIGINAL ECS storage (tree ids are indices into it, not into Packed)
	@param Direction vector -- should be normalized, distances are in units of it
	@return number? -- hit distance, nil if nothing was hit
]=]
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