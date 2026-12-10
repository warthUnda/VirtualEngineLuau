--!strict
--!optimize 2

--[=[
	@class QuadRenderer
	Billboard sprite staging and front-to-back odd-scanline compositing subsystem.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const SharedRenderFolder = SharedFolder:WaitForChild("Systems"):WaitForChild("Render")
const ClientFolder = script.Parent.Parent.Parent
const ClientRenderFolder = script.Parent

-- Libraries --
const RenderConfig = require(SharedFolder:WaitForChild("Configs"):WaitForChild("RenderConfig"))
const OopListModule = require(SharedFolder:WaitForChild("SubSystems"):WaitForChild("OopLinker"):WaitForChild("OopList"))
const CameraService =
	require(ClientFolder:WaitForChild("SubSystems"):WaitForChild("Camera"):WaitForChild("CameraService"))
const TextureTable = require(SharedRenderFolder:WaitForChild("Texture"):WaitForChild("TextureTable"))
const RenderMath = require(ClientRenderFolder:WaitForChild("Geometry"):WaitForChild("RenderMath"))
const WorkerPartitionHelper = require(ClientRenderFolder:WaitForChild("Rasterizer"):WaitForChild("WorkerPartitionHelper"))
const QuadRendererHelper = require(script:WaitForChild("QuadRendererHelper"))

-- Configs --
const TEXTURE_SIZE = RenderConfig.TextureSize :: number
const NEAR_CLIP, FAR_CLIP = RenderConfig.RenderNearClip :: number, RenderConfig.RenderFarClip :: number
const SPRITE_STRIDE = QuadRendererHelper.SpriteStride :: number
const INITIAL_SPRITE_CAP = RenderConfig.MaxVisibleSprites :: number
const DEFAULT_WHITE = Color3.new(1, 1, 1)

export type RendererLike = {
	Width: number, Height: number, ActiveFrameWidth: number, ActiveFrameHeight: number,
	CurrentFrame: number, FrameInFlight: boolean, PixelBuffer: buffer?, ZBuffer: buffer?,
	EditableImage: EditableImage?, CameraFrame: RenderMath.CameraFrame, OnFrameComplete: ((self: any) -> ())?,
}

export type QuadRenderer = {
	ClassName: string, LastCompositedFrame: number, LastDrawnCount: number, SpriteCapacity: number,
	StagingBuffer: buffer, OrderBuffer: buffer, DispatchSlice: buffer,
	StageSpritesToBuffer: (
		self: QuadRenderer,
		MainRenderer: RendererLike,
		RowWorkDiff: buffer?,
		CustomOopList: { any }?
	) -> (buffer, number),
	Composite: (self: QuadRenderer, MainRenderer: RendererLike, CustomOopList: { any }?) -> number,
	Destroy: (self: QuadRenderer) -> (),
}

-- Buffers
const EmptySpriteSlice = buffer.create(0) :: buffer

-- Tables --
local QuadRenderer = {
	HasBandOverlap = QuadRendererHelper.HasBandOverlap,
	RasterizeSpriteBand = QuadRendererHelper.RasterizeSpriteBand,
}
QuadRenderer.__index = QuadRenderer

-- Local Functions --

local function EnsureSpriteCapacity(self: QuadRenderer, Needed: number)
	if Needed <= self.SpriteCapacity then
		return
	end
	const NewCap = math.max(Needed, self.SpriteCapacity * 2) :: number
	const NewStaging, NewOrder = buffer.create(NewCap * SPRITE_STRIDE), buffer.create(NewCap * 4)
	buffer.copy(NewStaging, 0, self.StagingBuffer, 0, buffer.len(self.StagingBuffer))
	buffer.copy(NewOrder, 0, self.OrderBuffer, 0, buffer.len(self.OrderBuffer))
	self.StagingBuffer, self.OrderBuffer, self.SpriteCapacity = NewStaging, NewOrder, NewCap
end

local function SortSpriteOrderDescending(StagingBuf: buffer, OrderBuf: buffer, Count: number)
	for i = 1, Count - 1 do
		const KeyIdx = buffer.readu32(OrderBuf, i * 4) :: number
		const KeyInvZ = buffer.readf32(StagingBuf, KeyIdx * SPRITE_STRIDE) :: number
		local j = i - 1 :: number
		while j >= 0 do
			const CurIdx = buffer.readu32(OrderBuf, j * 4) :: number
			if buffer.readf32(StagingBuf, CurIdx * SPRITE_STRIDE) >= KeyInvZ then
				break
			end
			buffer.writeu32(OrderBuf, (j + 1) * 4, CurIdx)
			j -= 1
		end
		buffer.writeu32(OrderBuf, (j + 1) * 4, KeyIdx)
	end
end

local function StageOneSprite(
	self: QuadRenderer, Obj: any, VisibleCount: number,
	CamPos: vector, CamRight: vector, CamUp: vector, CamLook: vector,
	FocalLength: number, HalfWidth: number, HalfHeight: number, MaxW: number, MaxH: number, RowWorkDiff: buffer?
): number
	if not Obj.IsRenderable or not Obj:IsRenderable() then
		return VisibleCount
	end

	const WorldPos: Vector3, Size: Vector3 = Obj.Position, Obj.Size
	if Size.X <= 0 or Size.Y <= 0 then
		return VisibleCount
	end
	const Rel = vector.create(WorldPos.X, WorldPos.Y, WorldPos.Z) - CamPos
	const CenterZ = vector.dot(Rel, CamLook) :: number
	if CenterZ < NEAR_CLIP or CenterZ > FAR_CLIP then
		return VisibleCount
	end

	local TextureId = Obj:GetTextureId() :: number
	local TexBuf = if TextureId > 0 then TextureTable.GetTextureBuffer(TextureId) else nil
	if TexBuf == nil then
		const CustomBuf: buffer? = Obj:GetTextureBuffer()
		if CustomBuf ~= nil then
			TextureId = TextureTable.RegisterBuffer(CustomBuf)
			TexBuf = if TextureId > 0 then TextureTable.GetTextureBuffer(TextureId) else nil
		end
	end
	if TexBuf == nil then
		return VisibleCount
	end

	const InvZ = 1 / CenterZ :: number
	const Scale = InvZ * FocalLength :: number
	const ScreenCenterX = vector.dot(Rel, CamRight) * Scale + HalfWidth :: number
	const ScreenCenterY = -vector.dot(Rel, CamUp) * Scale + HalfHeight :: number
	const HalfScreenW = (Size.X * 0.5) * Scale :: number
	local HalfScreenH = (Size.Y * 0.5) * Scale :: number
	if Obj.BillboardMode == "Cylindrical" then
		HalfScreenH *= math.max(0.25, math.abs(CamUp.y))
	end

	const QuadLeft, QuadRight = ScreenCenterX - HalfScreenW, ScreenCenterX + HalfScreenW
	const QuadTop, QuadBottom = ScreenCenterY - HalfScreenH, ScreenCenterY + HalfScreenH
	const MinX, MaxX = math.max(0, math.floor(QuadLeft)), math.min(MaxW, math.floor(QuadRight))
	const MinY, MaxY = math.max(0, math.floor(QuadTop)), math.min(MaxH, math.floor(QuadBottom))
	const FirstOddY = bit32.bor(MinY, 1) :: number
	const LastOddY = if bit32.band(MaxY, 1) == 1 then MaxY else MaxY - 1 :: number
	const QuadW, QuadH = QuadRight - QuadLeft, QuadBottom - QuadTop
	if MinX > MaxX or FirstOddY > LastOddY or QuadW <= 1e-3 or QuadH <= 1e-3 then
		return VisibleCount
	end

	EnsureSpriteCapacity(self, VisibleCount + 1)
	const Tint: Color3 = Obj.Color or DEFAULT_WHITE
	const Cutoff = (Obj.AlphaCutoff or 128) :: number
	QuadRendererHelper.WriteSpriteRecord(
		self.StagingBuffer, VisibleCount, InvZ, MinX, MaxX, FirstOddY, LastOddY,
		QuadLeft, QuadTop, 1 / QuadW, 1 / QuadH, TextureId, Cutoff, Obj.FlipX == true, Tint.R, Tint.G, Tint.B
	)
	buffer.writeu32(self.OrderBuffer, VisibleCount * 4, VisibleCount)
	if RowWorkDiff ~= nil then
		WorkerPartitionHelper.RecordTriangleRowWork(RowWorkDiff, MinX, MaxX, FirstOddY, LastOddY, TextureId)
	end
	return VisibleCount + 1
end

-- Functions --
-- ============================================================================
-- 1. LIFECYCLE, STAGING & COMPOSITING
-- ============================================================================

--[=[
	Creates a new `QuadRenderer` instance.
	@return QuadRenderer -- Newly allocated sprite renderer.
]=]
function QuadRenderer.New(): QuadRenderer
	const Raw = {
		ClassName = "QuadRenderer",
		LastCompositedFrame = -1,
		LastDrawnCount = 0,
		SpriteCapacity = INITIAL_SPRITE_CAP,
		StagingBuffer = buffer.create(INITIAL_SPRITE_CAP * SPRITE_STRIDE),
		OrderBuffer = buffer.create(INITIAL_SPRITE_CAP * 4),
		DispatchSlice = EmptySpriteSlice,
	}
	return (setmetatable(Raw, QuadRenderer) :: any) :: QuadRenderer
end

--[=[
	Projects visible billboard sprites into a front-to-back `48B`-per-sprite slice buffer.
	@param MainRenderer RendererLike -- Active renderer state supplying dimensions and camera.
	@param RowWorkDiff buffer? -- Optional `(Height + 1) * 4` row cost difference array.
	@param CustomOopList { any }? -- Optional override list of sprite objects.
	@return (buffer, number) -- Compact sprite slice buffer and staged sprite count.
]=]
function QuadRenderer.StageSpritesToBuffer(
	self: QuadRenderer,
	MainRenderer: RendererLike,
	RowWorkDiff: buffer?,
	CustomOopList: { any }?
): (buffer, number)
	const Width = if MainRenderer.ActiveFrameWidth > 0 then MainRenderer.ActiveFrameWidth else MainRenderer.Width :: number
	const Height = if MainRenderer.ActiveFrameHeight > 0 then MainRenderer.ActiveFrameHeight else MainRenderer.Height :: number
	if Width <= 0 or Height <= 0 then
		self.LastDrawnCount = 0
		return EmptySpriteSlice, 0
	end

	const MaxW, MaxH = Width - 1, Height - 1
	local CamPos: vector, CamRight: vector, CamUp: vector, CamLook: vector
	local FocalLength: number, HalfWidth: number, HalfHeight: number
	if MainRenderer.CameraFrame and MainRenderer.CameraFrame.FocalLength > 0 then
		const Frame = MainRenderer.CameraFrame
		CamPos, CamRight, CamUp, CamLook = Frame.Pos, Frame.Right, Frame.Up, Frame.Look
		FocalLength, HalfWidth, HalfHeight = Frame.FocalLength, Frame.HalfWidth, Frame.HalfHeight
	else
		const CamObj = CameraService.GetActiveCamera()
		const CamCF = CamObj.CameraCFrame
		const Pos, Right, Up, Look = CamCF.Position, CamCF.RightVector, CamCF.UpVector, CamCF.LookVector
		CamPos, CamRight = vector.create(Pos.X, Pos.Y, Pos.Z), vector.create(Right.X, Right.Y, Right.Z)
		CamUp, CamLook = vector.create(Up.X, Up.Y, Up.Z), vector.create(Look.X, Look.Y, Look.Z)
		FocalLength = RenderMath.GetProjectionParameters(CamObj.CameraFOV, Width, Height)
		HalfWidth, HalfHeight = Width * 0.5, Height * 0.5
	end

	local VisibleCount = 0 :: number
	if CustomOopList ~= nil then
		const DenseLen = #CustomOopList :: number
		if DenseLen > 0 then
			for i = 1, DenseLen do
				const Obj = CustomOopList[i]
				if Obj ~= nil then
					VisibleCount = StageOneSprite(
						self, Obj, VisibleCount, CamPos, CamRight, CamUp, CamLook, FocalLength, HalfWidth, HalfHeight, MaxW, MaxH, RowWorkDiff
					)
				end
			end
		else
			for _, Obj in pairs(CustomOopList) do
				VisibleCount = StageOneSprite(
					self, Obj, VisibleCount, CamPos, CamRight, CamUp, CamLook, FocalLength, HalfWidth, HalfHeight, MaxW, MaxH, RowWorkDiff
				)
			end
		end
	else
		const Pool = OopListModule.SharedPool
		const SharedList = Pool.OopList
		for OopId = 1, Pool.NextOopId - 1 do
			const Obj = SharedList[OopId]
			if Obj ~= nil then
				VisibleCount = StageOneSprite(
					self, Obj, VisibleCount, CamPos, CamRight, CamUp, CamLook, FocalLength, HalfWidth, HalfHeight, MaxW, MaxH, RowWorkDiff
				)
			end
		end
	end

	self.LastDrawnCount = VisibleCount
	if VisibleCount <= 0 then
		return EmptySpriteSlice, 0
	end
	if VisibleCount > 1 then
		SortSpriteOrderDescending(self.StagingBuffer, self.OrderBuffer, VisibleCount)
	end

	const NeededBytes = VisibleCount * SPRITE_STRIDE :: number
	const BucketBytes = ((NeededBytes + 1023) // 1024) * 1024 :: number
	local OutSlice = self.DispatchSlice
	if buffer.len(OutSlice) < NeededBytes or buffer.len(OutSlice) > BucketBytes + 1024 then
		OutSlice = buffer.create(BucketBytes)
		self.DispatchSlice = OutSlice
	end
	for i = 0, VisibleCount - 1 do
		buffer.copy(
			OutSlice, i * SPRITE_STRIDE, self.StagingBuffer, buffer.readu32(self.OrderBuffer, i * 4) * SPRITE_STRIDE, SPRITE_STRIDE
		)
	end
	return OutSlice, VisibleCount
end

--[=[
	Synchronously composites all visible sprites into `MainRenderer.PixelBuffer` and `ZBuffer`.
	@param MainRenderer RendererLike -- Active renderer state containing target pixel/Z buffers.
	@param CustomOopList { any }? -- Optional override list of sprite objects.
	@return number -- Number of visible sprites composited.
]=]
function QuadRenderer.RenderAllObjects(self: QuadRenderer, MainRenderer: RendererLike, CustomOopList: { any }?): number
	const PixelBuf, ZBuf = MainRenderer.PixelBuffer, MainRenderer.ZBuffer
	if not PixelBuf or not ZBuf then
		self.LastDrawnCount = 0
		return 0
	end
	const Width = if MainRenderer.ActiveFrameWidth > 0 then MainRenderer.ActiveFrameWidth else MainRenderer.Width :: number
	const Height = if MainRenderer.ActiveFrameHeight > 0 then MainRenderer.ActiveFrameHeight else MainRenderer.Height :: number
	const PackedHeight = math.max(1, Height // 2) :: number
	const ExpectedBytes = Width * PackedHeight * 4 :: number
	if ExpectedBytes <= 0 or buffer.len(PixelBuf) < ExpectedBytes or buffer.len(ZBuf) < ExpectedBytes then
		self.LastDrawnCount = 0
		return 0
	end
	const SpriteSlice, SpriteCount = self:StageSpritesToBuffer(MainRenderer, nil, CustomOopList)
	if SpriteCount > 0 then
		QuadRendererHelper.RasterizeSpriteBand(
			PixelBuf, ZBuf, Width, 0, Height - 1, SpriteSlice, SpriteCount, TextureTable.GetAllCachedBuffers(), TEXTURE_SIZE
		)
	end
	self.LastCompositedFrame = MainRenderer.CurrentFrame
	return SpriteCount
end

--[=[
	Resets `QuadRenderer` state on teardown.
]=]
function QuadRenderer.Destroy(self: QuadRenderer)
	self.LastDrawnCount = 0
end

return QuadRenderer
