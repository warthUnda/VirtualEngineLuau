--!strict
--!native
--!optimize 2

-- Libraries --
const RenderConfig = require(script.Parent.Parent.Parent.Parent:WaitForChild("Configs"):WaitForChild("RenderConfig"))
const BvhBuildHelper = require(script.Parent:WaitForChild("BvhBuildHelper"))

-- Configs --
const NEAR_CLIP = RenderConfig.RenderNearClip :: number
const FAR_CLIP = RenderConfig.RenderFarClip :: number
const STACK_SIZE = 256 :: number
const NODE_STRIDE = 32 :: number
const NODE_FIRST = 12 :: number
const NODE_MAX = 16 :: number
const NODE_COUNT = 28 :: number
const NODE_AXIS = 30 :: number
const BOUNDS_STRIDE = 24 :: number
const BOUNDS_MAX = 12 :: number

export type Tree = BvhBuildHelper.TreeData

export type Frustum = {
	Pos: vector, Right: vector, Up: vector, Look: vector, GuardBandX: number, GuardBandY: number,
}

export type Ray = {
	Origin: vector, Direction: vector,
}

export type RayVisitor = (ItemId: number, EnterDist: number) -> number?

-- Tables --
const TraversalStack = table.create(STACK_SIZE, 0) :: { number }
const TraversalDist = table.create(STACK_SIZE, 0) :: { number }
const RayScratch = { OriginX = 0, OriginY = 0, OriginZ = 0, InvX = 0, InvY = 0, InvZ = 0 }

local BvhQueryHelper = {}

-- Local Functions --
local function SafeInverse(Value: number): number
	if math.abs(Value) < 1e-12 then
		return if Value < 0 then -1e12 else 1e12
	end
	return 1 / Value
end

local function BoxEnterDistance(Buf: buffer, MinOff: number, MaxOff: number, MaxDist: number): number
	const T1X = (buffer.readf32(Buf, MinOff) - RayScratch.OriginX) * RayScratch.InvX :: number
	const T2X = (buffer.readf32(Buf, MaxOff) - RayScratch.OriginX) * RayScratch.InvX :: number
	const T1Y = (buffer.readf32(Buf, MinOff + 4) - RayScratch.OriginY) * RayScratch.InvY :: number
	const T2Y = (buffer.readf32(Buf, MaxOff + 4) - RayScratch.OriginY) * RayScratch.InvY :: number
	const T1Z = (buffer.readf32(Buf, MinOff + 8) - RayScratch.OriginZ) * RayScratch.InvZ :: number
	const T2Z = (buffer.readf32(Buf, MaxOff + 8) - RayScratch.OriginZ) * RayScratch.InvZ :: number
	const Enter = math.max(0, math.min(T1X, T2X), math.min(T1Y, T2Y), math.min(T1Z, T2Z)) :: number
	const Exit = math.min(MaxDist, math.max(T1X, T2X), math.max(T1Y, T2Y), math.max(T1Z, T2Z)) :: number
	return if Enter <= Exit then Enter else math.huge
end

-- Functions --
-- ============================================================================
-- 1. BVH FRUSTUM & RAY QUERIES
-- ============================================================================

--[=[
	Queries all items intersecting `Cam` in near-to-far traversal order,
	optionally partitioned across `(ShardIdx, ShardCount)` for parallel multi-Actor culling.
	@param Tree Tree -- Built BVH tree.
	@param Cam Frustum -- Camera frustum descriptor.
	@param Out buffer -- Output `u32` buffer for visible item IDs.
	@param MaxOut number -- Maximum item IDs to write into `Out`.
	@param ShardIdx number? -- Optional 1-based shard index for parallel culling.
	@param ShardCount number? -- Optional total shard count for parallel culling.
	@return number -- Number of visible item IDs written to `Out`.
]=]
function BvhQueryHelper.QueryFrustum(
	Tree: Tree, Cam: Frustum, Out: buffer, MaxOut: number, ShardIdx: number?, ShardCount: number?
): number
	if Tree.NodeCount == 0 or MaxOut <= 0 then
		return 0
	end
	const UseShard = (ShardIdx ~= nil and ShardCount ~= nil and ShardCount > 1) :: boolean
	const ShardRem = if UseShard then (ShardIdx :: number) - 1 else 0 :: number
	const ShardDiv = if UseShard then ShardCount :: number else 1 :: number
	const Nodes, Bounds, Ids = Tree.Nodes, Tree.Bounds, Tree.Ids
	const PosX, PosY, PosZ = Cam.Pos.x, Cam.Pos.y, Cam.Pos.z
	const RightX, RightY, RightZ = Cam.Right.x, Cam.Right.y, Cam.Right.z
	const UpX, UpY, UpZ = Cam.Up.x, Cam.Up.y, Cam.Up.z
	const LookX, LookY, LookZ = Cam.Look.x, Cam.Look.y, Cam.Look.z
	const ARightX, ARightY, ARightZ = math.abs(RightX), math.abs(RightY), math.abs(RightZ)
	const AUpX, AUpY, AUpZ = math.abs(UpX), math.abs(UpY), math.abs(UpZ)
	const ALookX, ALookY, ALookZ = math.abs(LookX), math.abs(LookY), math.abs(LookZ)
	const GuardX, GuardY = Cam.GuardBandX, Cam.GuardBandY

	local Found, Top = 0, 1
	TraversalStack[1] = 0

	while Top > 0 do
		const Entry = TraversalStack[Top] :: number
		Top -= 1
		const NodeIdx, KnownInside = Entry // 2, Entry % 2 == 1
		const Off = NodeIdx * NODE_STRIDE :: number

		local Inside = KnownInside
		if not KnownInside then
			const MinX, MinY, MinZ = buffer.readf32(Nodes, Off), buffer.readf32(Nodes, Off + 4), buffer.readf32(Nodes, Off + 8)
			const MaxX, MaxY, MaxZ = buffer.readf32(Nodes, Off + NODE_MAX), buffer.readf32(Nodes, Off + NODE_MAX + 4), buffer.readf32(Nodes, Off + NODE_MAX + 8)
			const ExtX, ExtY, ExtZ = (MaxX - MinX) * 0.5, (MaxY - MinY) * 0.5, (MaxZ - MinZ) * 0.5
			const RelX, RelY, RelZ = (MinX + MaxX) * 0.5 - PosX, (MinY + MaxY) * 0.5 - PosY, (MinZ + MaxZ) * 0.5 - PosZ

			const CenterZ = RelX * LookX + RelY * LookY + RelZ * LookZ :: number
			const DepthExt = ALookX * ExtX + ALookY * ExtY + ALookZ * ExtZ :: number
			const ZMax, ZMin = CenterZ + DepthExt, CenterZ - DepthExt
			if ZMax < NEAR_CLIP or ZMin > FAR_CLIP then
				continue
			end
			const ClampedZMax = math.max(ZMax, NEAR_CLIP) :: number
			const CenterX = RelX * RightX + RelY * RightY + RelZ * RightZ :: number
			const SideExtX = ARightX * ExtX + ARightY * ExtY + ARightZ * ExtZ :: number
			if math.abs(CenterX) - SideExtX > ClampedZMax * GuardX then
				continue
			end
			const CenterY = RelX * UpX + RelY * UpY + RelZ * UpZ :: number
			const SideExtY = AUpX * ExtX + AUpY * ExtY + AUpZ * ExtZ :: number
			if math.abs(CenterY) - SideExtY > ClampedZMax * GuardY then
				continue
			end
			Inside = ZMin >= NEAR_CLIP and ZMax <= FAR_CLIP
				and math.abs(CenterX) + SideExtX <= ZMin * GuardX
				and math.abs(CenterY) + SideExtY <= ZMin * GuardY
		end

		const Count = buffer.readu16(Nodes, Off + NODE_COUNT) :: number
		if Count == 0 then
			const Left = buffer.readu32(Nodes, Off + NODE_FIRST) :: number
			const Axis = buffer.readu16(Nodes, Off + NODE_AXIS) :: number
			const LookAlong = if Axis == 0 then LookX elseif Axis == 1 then LookY else LookZ
			const Near, Far = if LookAlong >= 0 then Left else Left + 1, if LookAlong >= 0 then Left + 1 else Left
			const Flag = if Inside then 1 else 0
			TraversalStack[Top + 1], TraversalStack[Top + 2] = Far * 2 + Flag, Near * 2 + Flag
			Top += 2
			continue
		end

		const First = buffer.readu32(Nodes, Off + NODE_FIRST) :: number
		if Inside or Count == 1 then
			if not UseShard then
				const CopyCount = math.min(Count, MaxOut - Found) :: number
				buffer.copy(Out, Found * 4, Ids, First * 4, CopyCount * 4)
				Found += CopyCount
				if Found >= MaxOut then
					return Found
				end
				continue
			end
			for K = First, First + Count - 1 do
				const ItemId = buffer.readu32(Ids, K * 4) :: number
				if ItemId % ShardDiv ~= ShardRem then
					continue
				end
				buffer.writeu32(Out, Found * 4, ItemId)
				Found += 1
				if Found >= MaxOut then
					return Found
				end
			end
			continue
		end

		for K = First, First + Count - 1 do
			const ItemId = buffer.readu32(Ids, K * 4) :: number
			if UseShard and ItemId % ShardDiv ~= ShardRem then
				continue
			end
			const B = K * BOUNDS_STRIDE :: number
			const IMinX, IMinY, IMinZ = buffer.readf32(Bounds, B), buffer.readf32(Bounds, B + 4), buffer.readf32(Bounds, B + 8)
			const IMaxX, IMaxY, IMaxZ = buffer.readf32(Bounds, B + BOUNDS_MAX), buffer.readf32(Bounds, B + BOUNDS_MAX + 4), buffer.readf32(Bounds, B + BOUNDS_MAX + 8)
			const IExtX, IExtY, IExtZ = (IMaxX - IMinX) * 0.5, (IMaxY - IMinY) * 0.5, (IMaxZ - IMinZ) * 0.5
			const IRelX, IRelY, IRelZ = (IMinX + IMaxX) * 0.5 - PosX, (IMinY + IMaxY) * 0.5 - PosY, (IMinZ + IMaxZ) * 0.5 - PosZ
			const ICZ = IRelX * LookX + IRelY * LookY + IRelZ * LookZ :: number
			const IDepthExt = ALookX * IExtX + ALookY * IExtY + ALookZ * IExtZ :: number
			const IZMax = ICZ + IDepthExt :: number
			if IZMax < NEAR_CLIP or ICZ - IDepthExt > FAR_CLIP then
				continue
			end
			const IClampedZ = math.max(IZMax, NEAR_CLIP) :: number
			if math.abs(IRelX * RightX + IRelY * RightY + IRelZ * RightZ) - (ARightX * IExtX + ARightY * IExtY + ARightZ * IExtZ) > IClampedZ * GuardX then
				continue
			end
			if math.abs(IRelX * UpX + IRelY * UpY + IRelZ * UpZ) - (AUpX * IExtX + AUpY * IExtY + AUpZ * IExtZ) > IClampedZ * GuardY then
				continue
			end
			buffer.writeu32(Out, Found * 4, ItemId)
			Found += 1
			if Found >= MaxOut then
				return Found
			end
		end
	end
	return Found
end

--[=[
	Casts `RayIn` up to `MaxDist`, invoking `Visit(ItemId, EnterDist)` on candidate leaf items.
	@param Tree Tree -- Built BVH tree.
	@param RayIn Ray -- Ray origin and direction.
	@param MaxDist number -- Maximum ray distance.
	@param Visit RayVisitor -- Callback returning hit distance for candidate item ID.
	@return number? -- Closest hit distance or `nil` if unhit.
]=]
function BvhQueryHelper.Raycast(Tree: Tree, RayIn: Ray, MaxDist: number, Visit: RayVisitor): number?
	if Tree.NodeCount == 0 then
		return nil
	end
	RayScratch.OriginX, RayScratch.OriginY, RayScratch.OriginZ = RayIn.Origin.x, RayIn.Origin.y, RayIn.Origin.z
	RayScratch.InvX, RayScratch.InvY, RayScratch.InvZ =
		SafeInverse(RayIn.Direction.x), SafeInverse(RayIn.Direction.y), SafeInverse(RayIn.Direction.z)

	const Nodes, Ids, Bounds = Tree.Nodes, Tree.Ids, Tree.Bounds
	local Best, Hit = MaxDist, false
	const RootEnter = BoxEnterDistance(Nodes, 0, NODE_MAX, Best)
	if RootEnter == math.huge then
		return nil
	end

	local Top = 1 :: number
	TraversalStack[1], TraversalDist[1] = 0, RootEnter
	while Top > 0 do
		const NodeIdx, Enter = TraversalStack[Top], TraversalDist[Top]
		Top -= 1
		if Enter > Best then
			continue
		end
		const Off = NodeIdx * NODE_STRIDE :: number
		const Count = buffer.readu16(Nodes, Off + NODE_COUNT) :: number
		if Count == 0 then
			const Left = buffer.readu32(Nodes, Off + NODE_FIRST) :: number
			const LeftOff = Left * NODE_STRIDE :: number
			const RightOff = LeftOff + NODE_STRIDE :: number
			const LeftEnter = BoxEnterDistance(Nodes, LeftOff, LeftOff + NODE_MAX, Best)
			const RightEnter = BoxEnterDistance(Nodes, RightOff, RightOff + NODE_MAX, Best)
			const NearIdx, NearEnter = if LeftEnter <= RightEnter then Left else Left + 1, if LeftEnter <= RightEnter then LeftEnter else RightEnter
			const FarIdx, FarEnter = if LeftEnter <= RightEnter then Left + 1 else Left, if LeftEnter <= RightEnter then RightEnter else LeftEnter
			if FarEnter < math.huge then
				Top += 1; TraversalStack[Top], TraversalDist[Top] = FarIdx, FarEnter
			end
			if NearEnter < math.huge then
				Top += 1; TraversalStack[Top], TraversalDist[Top] = NearIdx, NearEnter
			end
			continue
		end

		const First = buffer.readu32(Nodes, Off + NODE_FIRST) :: number
		for K = First, First + Count - 1 do
			const B = K * BOUNDS_STRIDE :: number
			const ItemEnter = BoxEnterDistance(Bounds, B, B + BOUNDS_MAX, Best)
			if ItemEnter == math.huge then
				continue
			end
			const Result = Visit(buffer.readu32(Ids, K * 4), ItemEnter)
			if Result ~= nil and Result <= Best then
				Best, Hit = Result, true
			end
		end
	end
	return if Hit then Best else nil
end

return BvhQueryHelper
