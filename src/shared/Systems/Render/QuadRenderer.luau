--!strict
--!native
--!optimize 2

--[=[
	@class QuadRenderer
	Parallel-ready billboard sprite stage & compositor supporting both worker Y-band
	depth-tested rasterization (`StageSpritesToBuffer` + `RasterizeSpriteBand`) and
	single-thread fallback (`Composite` / `DrawFrame`).
]=]

const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const RenderConfig = require(SharedFolder:WaitForChild("Configs"):WaitForChild("RenderConfig"))
const OopListModule = require(SharedFolder:WaitForChild("SubSystems"):WaitForChild("OopLinker"):WaitForChild("OopList"))
const CameraService = require(SharedFolder:WaitForChild("SubSystems"):WaitForChild("Camera"):WaitForChild("CameraService"))
const TextureTable = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Render"):WaitForChild("Texture"):WaitForChild("TextureTable"))
const RenderMath = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Render"):WaitForChild("Core"):WaitForChild("RenderMath"))
const WorkerPartitionHelper = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Render"):WaitForChild("Controller"):WaitForChild("WorkerPartitionHelper"))
const QuadRendererHelper = require(script.Parent:WaitForChild("QuadRendererHelper"))

const TEXTURE_SIZE = RenderConfig.TextureSize :: number
const NEAR_CLIP, FAR_CLIP = RenderConfig.RenderNearClip :: number, RenderConfig.RenderFarClip :: number
const SPRITE_STRIDE = QuadRendererHelper.SpriteStride :: number
const INITIAL_SPRITE_CAP = (RenderConfig.MaxVisibleSprites or 256) :: number
const EmptySpriteSlice = buffer.create(0) :: buffer

export type RendererLike = {
	Width: number, Height: number, ActiveFrameWidth: number, ActiveFrameHeight: number,
	CurrentFrame: number, FrameInFlight: boolean,
	PixelBuffer: buffer?, ZBuffer: buffer?, EditableImage: EditableImage?,
	CameraFrame: RenderMath.CameraFrame, OnFrameComplete: ((self: any) -> ())?,
}

export type QuadRenderer = {
	ClassName: string, Initialized: boolean, BoundRenderer: RendererLike?,
	LastCompositedFrame: number, LastDrawnCount: number, SpriteCapacity: number,
	StagingBuffer: buffer, OrderBuffer: buffer, DispatchSlice: buffer,
	Init: (self: QuadRenderer, MainRenderer: RendererLike?) -> (),
	StageSpritesToBuffer: (
		self: QuadRenderer, MainRenderer: RendererLike, RowWorkDiff: buffer?, CustomOopList: { any }?
	) -> (buffer, number),
	Composite: (self: QuadRenderer, MainRenderer: RendererLike, CustomOopList: { any }?) -> number,
	DrawFrame: (self: QuadRenderer, MainRenderer: RendererLike?, CustomOopList: { any }?) -> number,
	Destroy: (self: QuadRenderer) -> (),
}

local QuadRenderer = {
	HasBandOverlap = QuadRendererHelper.HasBandOverlap,
	RasterizeSpriteBand = QuadRendererHelper.RasterizeSpriteBand,
}
QuadRenderer.__index = QuadRenderer

local function ensureSpriteCapacity(self: QuadRenderer, Needed: number)
	if Needed <= self.SpriteCapacity then return end
	const NewCap = math.max(Needed, self.SpriteCapacity * 2) :: number
	const NewStaging, NewOrder = buffer.create(NewCap * SPRITE_STRIDE), buffer.create(NewCap * 4)
	buffer.copy(NewStaging, 0, self.StagingBuffer, 0, buffer.len(self.StagingBuffer))
	buffer.copy(NewOrder, 0, self.OrderBuffer, 0, buffer.len(self.OrderBuffer))
	self.StagingBuffer, self.OrderBuffer, self.SpriteCapacity = NewStaging, NewOrder, NewCap
end

local function sortSpriteOrderDescending(StagingBuf: buffer, OrderBuf: buffer, Count: number)
	for i = 1, Count - 1 do
		const KeyIdx = buffer.readu32(OrderBuf, i * 4) :: number
		const KeyInvZ = buffer.readf32(StagingBuf, KeyIdx * SPRITE_STRIDE) :: number
		local j = i - 1 :: number
		while j >= 0 do
			const CurIdx = buffer.readu32(OrderBuf, j * 4) :: number
			if buffer.readf32(StagingBuf, CurIdx * SPRITE_STRIDE) >= KeyInvZ then break end
			buffer.writeu32(OrderBuf, (j + 1) * 4, CurIdx)
			j -= 1
		end
		buffer.writeu32(OrderBuf, (j + 1) * 4, KeyIdx)
	end
end

function QuadRenderer.New(): QuadRenderer
	const Raw = {
		ClassName = "QuadRenderer", Initialized = false, BoundRenderer = nil :: RendererLike?,
		LastCompositedFrame = -1, LastDrawnCount = 0, SpriteCapacity = INITIAL_SPRITE_CAP,
		StagingBuffer = buffer.create(INITIAL_SPRITE_CAP * SPRITE_STRIDE),
		OrderBuffer = buffer.create(INITIAL_SPRITE_CAP * 4),
		DispatchSlice = EmptySpriteSlice,
	}
	return (setmetatable(Raw, QuadRenderer) :: any) :: QuadRenderer
end

function QuadRenderer.Init(self: QuadRenderer, MainRenderer: RendererLike?)
	if self.Initialized then return end
	self.BoundRenderer = MainRenderer
	if MainRenderer then
		MainRenderer.OnFrameComplete = function(CompletedRenderer: RendererLike)
			self:Composite(CompletedRenderer)
		end
	end
	self.Initialized = true
end

function QuadRenderer.StageSpritesToBuffer(
	self: QuadRenderer, MainRenderer: RendererLike, RowWorkDiff: buffer?, CustomOopList: { any }?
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

	const SourceList = CustomOopList or OopListModule.OopList
	local VisibleCount = 0 :: number
	for _, Obj in pairs(SourceList) do
		if type(Obj) ~= "table" or type(Obj.IsRenderable) ~= "function" or not Obj:IsRenderable() then continue end

		local TextureId = if type(Obj.GetTextureId) == "function" then Obj:GetTextureId() else 0 :: number
		if TextureId <= 0 or TextureTable.GetTextureBuffer(TextureId) == nil then
			const CustomBuf: buffer? = if type(Obj.GetTextureBuffer) == "function" then Obj:GetTextureBuffer() else nil
			if CustomBuf ~= nil then TextureId = TextureTable.RegisterBuffer(CustomBuf) end
		end
		if TextureId <= 0 or TextureTable.GetTextureBuffer(TextureId) == nil then continue end

		const WorldPos: Vector3, Size: Vector3 = Obj.Position, Obj.Size
		if Size.X <= 0 or Size.Y <= 0 then continue end
		const Rel = vector.create(WorldPos.X, WorldPos.Y, WorldPos.Z) - CamPos
		const CenterZ = vector.dot(Rel, CamLook) :: number
		if CenterZ < NEAR_CLIP or CenterZ > FAR_CLIP then continue end

		const InvZ = 1 / CenterZ :: number
		const Scale = InvZ * FocalLength :: number
		const ScreenCenterX, ScreenCenterY = vector.dot(Rel, CamRight) * Scale + HalfWidth, -vector.dot(Rel, CamUp) * Scale + HalfHeight
		const HalfScreenW = (Size.X * 0.5) * Scale :: number
		local HalfScreenH = (Size.Y * 0.5) * Scale :: number
		if Obj.BillboardMode == "Cylindrical" then HalfScreenH *= math.max(0.25, math.abs(CamUp.y)) end

		const QuadLeft, QuadRight = ScreenCenterX - HalfScreenW, ScreenCenterX + HalfScreenW
		const QuadTop, QuadBottom = ScreenCenterY - HalfScreenH, ScreenCenterY + HalfScreenH
		const MinX, MaxX = math.max(0, math.floor(QuadLeft)), math.min(MaxW, math.floor(QuadRight))
		const MinY, MaxY = math.max(0, math.floor(QuadTop)), math.min(MaxH, math.floor(QuadBottom))
		const QuadW, QuadH = QuadRight - QuadLeft, QuadBottom - QuadTop
		if MinX > MaxX or MinY > MaxY or QuadW <= 1e-3 or QuadH <= 1e-3 then continue end

		ensureSpriteCapacity(self, VisibleCount + 1)
		const Tint: Color3 = Obj.Color or Color3.new(1, 1, 1)
		const AlphaCutoff = if type(Obj.AlphaCutoff) == "number" then Obj.AlphaCutoff else 128 :: number
		QuadRendererHelper.WriteSpriteRecord(
			self.StagingBuffer, VisibleCount, InvZ, MinX, MaxX, MinY, MaxY,
			QuadLeft, QuadTop, 1 / QuadW, 1 / QuadH,
			TextureId, AlphaCutoff, Obj.FlipX == true, Tint.R, Tint.G, Tint.B
		)
		buffer.writeu32(self.OrderBuffer, VisibleCount * 4, VisibleCount)
		VisibleCount += 1
		if RowWorkDiff ~= nil then WorkerPartitionHelper.RecordTriangleRowWork(RowWorkDiff, MinX, MaxX, MinY, MaxY, TextureId) end
	end

	self.LastDrawnCount = VisibleCount
	if VisibleCount <= 0 then return EmptySpriteSlice, 0 end
	if VisibleCount > 1 then sortSpriteOrderDescending(self.StagingBuffer, self.OrderBuffer, VisibleCount) end

	const NeededBytes = VisibleCount * SPRITE_STRIDE :: number
	const BucketBytes = ((NeededBytes + 1023) // 1024) * 1024 :: number
	local OutSlice = self.DispatchSlice
	if buffer.len(OutSlice) < NeededBytes or buffer.len(OutSlice) > BucketBytes * 2 then
		OutSlice = buffer.create(BucketBytes)
		self.DispatchSlice = OutSlice
	end
	for i = 0, VisibleCount - 1 do
		buffer.copy(OutSlice, i * SPRITE_STRIDE, self.StagingBuffer, buffer.readu32(self.OrderBuffer, i * 4) * SPRITE_STRIDE, SPRITE_STRIDE)
	end
	return OutSlice, VisibleCount
end

function QuadRenderer.Composite(self: QuadRenderer, MainRenderer: RendererLike, CustomOopList: { any }?): number
	const PixelBuf, ZBuf = MainRenderer.PixelBuffer, MainRenderer.ZBuffer
	if not PixelBuf or not ZBuf then self.LastDrawnCount = 0; return 0 end
	const Width = if MainRenderer.ActiveFrameWidth > 0 then MainRenderer.ActiveFrameWidth else MainRenderer.Width :: number
	const Height = if MainRenderer.ActiveFrameHeight > 0 then MainRenderer.ActiveFrameHeight else MainRenderer.Height :: number
	const ExpectedBytes = Width * Height * 4 :: number
	if ExpectedBytes <= 0 or buffer.len(PixelBuf) < ExpectedBytes or buffer.len(ZBuf) < ExpectedBytes then
		self.LastDrawnCount = 0; return 0
	end
	const SpriteSlice, SpriteCount = self:StageSpritesToBuffer(MainRenderer, nil, CustomOopList)
	if SpriteCount > 0 then
		QuadRendererHelper.RasterizeSpriteBand(PixelBuf, ZBuf, Width, 0, Height - 1, SpriteSlice, SpriteCount, TextureTable.GetAllCachedBuffers(), TEXTURE_SIZE)
	end
	self.LastCompositedFrame = MainRenderer.CurrentFrame
	return SpriteCount
end

function QuadRenderer.DrawFrame(self: QuadRenderer, MainRenderer: RendererLike?, CustomOopList: { any }?): number
	const Target = MainRenderer or self.BoundRenderer
	if not Target or Target.FrameInFlight or self.LastCompositedFrame == Target.CurrentFrame then return self.LastDrawnCount end
	const Drawn = self:Composite(Target, CustomOopList)
	if Drawn > 0 and Target.EditableImage and Target.PixelBuffer then
		const Width = if Target.ActiveFrameWidth > 0 then Target.ActiveFrameWidth else Target.Width :: number
		const Height = if Target.ActiveFrameHeight > 0 then Target.ActiveFrameHeight else Target.Height :: number
		Target.EditableImage:WritePixelsBuffer(Vector2.zero, Vector2.new(Width, Height), Target.PixelBuffer)
	end
	return Drawn
end

function QuadRenderer.Destroy(self: QuadRenderer)
	self.Initialized = false
	if self.BoundRenderer and self.BoundRenderer.OnFrameComplete then self.BoundRenderer.OnFrameComplete = nil end
	self.BoundRenderer = nil
end

return QuadRenderer
