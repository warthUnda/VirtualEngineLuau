--!strict
--!native
--!optimize 2

--[=[
	@class QuadRenderer
	Dedicated DOOM-style billboard quad renderer that runs directly on top of the main
	3D Renderer's shared PixelBuffer and ZBuffer (1/Z per pixel).
	Reads polymorphic SpriteGameObjects from OopLinker's OopList, depth-tests every pixel
	against the main renderer's ZBuffer, and writes opaque sprite texels directly into the
	main PixelBuffer and ZBuffer before the single EditableImage upload.
]=]

-- Libraries --
local RenderConfig = require(
	game:GetService("ReplicatedStorage"):WaitForChild("Shared"):WaitForChild("Configs"):WaitForChild("RenderConfig")
)
local EcsConfigs = require(
	game:GetService("ReplicatedStorage"):WaitForChild("Shared"):WaitForChild("Configs"):WaitForChild("EcsConfigs")
)
local OopListModule = require(
	game:GetService("ReplicatedStorage")
		:WaitForChild("Shared")
		:WaitForChild("SubSystems")
		:WaitForChild("OopLinker")
		:WaitForChild("OopList")
)
local TextureTable = require(
	game:GetService("ReplicatedStorage")
		:WaitForChild("Shared")
		:WaitForChild("Systems")
		:WaitForChild("Render")
		:WaitForChild("Texture")
		:WaitForChild("TextureTable")
)
local CameraService = require(
	game:GetService("ReplicatedStorage")
		:WaitForChild("Shared")
		:WaitForChild("SubSystems")
		:WaitForChild("Camera")
		:WaitForChild("CameraService")
)
local RenderMath = require(
	game:GetService("ReplicatedStorage")
		:WaitForChild("Shared")
		:WaitForChild("Systems")
		:WaitForChild("Render")
		:WaitForChild("Core")
		:WaitForChild("RenderMath")
)

-- Configs --
local TEXTURE_SIZE = RenderConfig.TextureSize :: number
local NEAR_CLIP = RenderConfig.RenderNearClip :: number
local FAR_CLIP = RenderConfig.RenderFarClip :: number
local MAX_OOP_CAPACITY = EcsConfigs.OopListCapacity :: number

export type RendererLike = {
	Width: number,
	Height: number,
	ActiveFrameWidth: number,
	ActiveFrameHeight: number,
	CurrentFrame: number,
	FrameInFlight: boolean,
	PixelBuffer: buffer?,
	ZBuffer: buffer?,
	EditableImage: EditableImage?,
	CameraFrame: RenderMath.CameraFrame,
	OnFrameComplete: ((self: any) -> ())?,
}

type ProjectedQuad = {
	InvZ: number,
	MinX: number,
	MaxX: number,
	MinY: number,
	MaxY: number,
	QuadLeft: number,
	QuadTop: number,
	InvQuadW: number,
	InvQuadH: number,
	TextureBuf: buffer,
	TintR: number,
	TintG: number,
	TintB: number,
	FlipX: boolean,
	AlphaCutoff: number,
}

export type QuadRenderer = {
	ClassName: string,
	Initialized: boolean,
	BoundRenderer: RendererLike?,
	LastCompositedFrame: number,
	LastDrawnCount: number,
	Init: (self: QuadRenderer, MainRenderer: RendererLike?) -> (),
	Composite: (self: QuadRenderer, MainRenderer: RendererLike, CustomOopList: { any }?) -> number,
	DrawFrame: (self: QuadRenderer, MainRenderer: RendererLike?, CustomOopList: { any }?) -> number,
	Destroy: (self: QuadRenderer) -> (),
}

-- Preallocated scratch pool for visible projected quads (avoids per-frame heap allocations).
local QuadPool: { ProjectedQuad } = table.create(MAX_OOP_CAPACITY)
local VisibleQuads: { ProjectedQuad } = table.create(MAX_OOP_CAPACITY)

local function GetOrCreateQuadSlot(Index: number): ProjectedQuad
	local Slot = QuadPool[Index]
	if Slot then
		return Slot
	end
	local Created: ProjectedQuad = {
		InvZ = 0,
		MinX = 0,
		MaxX = 0,
		MinY = 0,
		MaxY = 0,
		QuadLeft = 0,
		QuadTop = 0,
		InvQuadW = 0,
		InvQuadH = 0,
		TextureBuf = buffer.create(0),
		TintR = 1,
		TintG = 1,
		TintB = 1,
		FlipX = false,
		AlphaCutoff = 128,
	}
	QuadPool[Index] = Created
	return Created
end

local QuadRenderer = {}
QuadRenderer.__index = QuadRenderer

-- Rasterizes a billboard quad directly into the main renderer's PixelBuffer and ZBuffer.
-- Uses 1/Z convention matching TileRasterizerMath (0 = sky/far, larger 1/Z = closer).
local function RasterizeBillboardQuad(PixelBuf: buffer, ZBuf: buffer, FrameW: number, Quad: ProjectedQuad)
	local TexBuf = Quad.TextureBuf
	local TexSize = TEXTURE_SIZE
	local TexMax = TexSize - 1
	local QuadInvZ = Quad.InvZ
	local MinX, MaxX = Quad.MinX, Quad.MaxX
	local MinY, MaxY = Quad.MinY, Quad.MaxY
	local QuadLeft, QuadTop = Quad.QuadLeft, Quad.QuadTop
	local InvQuadW, InvQuadH = Quad.InvQuadW, Quad.InvQuadH
	local TintR, TintG, TintB = Quad.TintR, Quad.TintG, Quad.TintB
	local HasTint = TintR < 0.999 or TintG < 0.999 or TintB < 0.999
	local FlipX = Quad.FlipX
	local AlphaCutoff = Quad.AlphaCutoff

	for Y = MinY, MaxY do
		local V = ((Y + 0.5) - QuadTop) * InvQuadH
		local TexY = math.clamp(math.floor(V * TexSize), 0, TexMax)
		local TexRowOff = TexY * TexSize * 4
		local DstRowOff = Y * FrameW * 4

		for X = MinX, MaxX do
			local DstOff = DstRowOff + X * 4

			-- Early-Z test against the main renderer's ZBuffer before sampling the texture.
			if QuadInvZ <= buffer.readf32(ZBuf, DstOff) then
				continue
			end

			local U = ((X + 0.5) - QuadLeft) * InvQuadW
			if FlipX then
				U = 1 - U
			end
			local TexX = math.clamp(math.floor(U * TexSize), 0, TexMax)
			local Texel = buffer.readu32(TexBuf, TexRowOff + TexX * 4)
			local Alpha = bit32.rshift(Texel, 24)

			if Alpha < AlphaCutoff then
				continue
			end

			if HasTint then
				local R = math.floor(bit32.band(Texel, 0xFF) * TintR)
				local G = math.floor(bit32.band(bit32.rshift(Texel, 8), 0xFF) * TintG)
				local B = math.floor(bit32.band(bit32.rshift(Texel, 16), 0xFF) * TintB)
				Texel = bit32.bor(R, bit32.lshift(G, 8), bit32.lshift(B, 16), bit32.lshift(Alpha, 24))
			end

			buffer.writeu32(PixelBuf, DstOff, Texel)
			buffer.writef32(ZBuf, DstOff, QuadInvZ)
		end
	end
end

--[=[
	Constructs a new QuadRenderer instance.
	@return QuadRenderer
]=]
function QuadRenderer.New(): QuadRenderer
	local self = setmetatable({
		ClassName = "QuadRenderer",
		Initialized = false,
		BoundRenderer = nil :: RendererLike?,
		LastCompositedFrame = -1,
		LastDrawnCount = 0,
	}, QuadRenderer)

	return (self :: any) :: QuadRenderer
end

--[=[
	Binds QuadRenderer to the main 3D Renderer so billboard quads are automatically composited
	onto its PixelBuffer & ZBuffer right before the EditableImage upload (for both sync and parallel frames).
	@param MainRenderer RendererLike? -- Main 3D Renderer instance.
]=]
function QuadRenderer:Init(MainRenderer: RendererLike?)
	if self.Initialized then
		return
	end

	self.BoundRenderer = MainRenderer
	if MainRenderer then
		MainRenderer.OnFrameComplete = function(CompletedRenderer: RendererLike)
			debug.profilebegin("QuadRenderer_Composite")
			self:Composite(CompletedRenderer)
			debug.profileend()
		end
	end

	self.Initialized = true
end

--[=[
	Projects and writes all renderable GameObjects from OopLinker's OopList directly into
	MainRenderer.PixelBuffer and MainRenderer.ZBuffer.
	@param MainRenderer RendererLike -- Main 3D Renderer owning PixelBuffer, ZBuffer, and CameraFrame.
	@param CustomOopList { any }? -- Optional override list (defaults to OopLinker/OopList.OopList).
	@return number -- Number of billboard quads drawn.
]=]
function QuadRenderer:Composite(MainRenderer: RendererLike, CustomOopList: { any }?): number
	local PixelBuf = MainRenderer.PixelBuffer
	local ZBuf = MainRenderer.ZBuffer
	if not PixelBuf or not ZBuf then
		self.LastDrawnCount = 0
		return 0
	end

	local Width = MainRenderer.ActiveFrameWidth > 0 and MainRenderer.ActiveFrameWidth or MainRenderer.Width
	local Height = MainRenderer.ActiveFrameHeight > 0 and MainRenderer.ActiveFrameHeight or MainRenderer.Height
	local ExpectedBytes = Width * Height * 4
	if ExpectedBytes <= 0 or buffer.len(PixelBuf) < ExpectedBytes or buffer.len(ZBuf) < ExpectedBytes then
		self.LastDrawnCount = 0
		return 0
	end

	local MaxW = Width - 1
	local MaxH = Height - 1

	local CamPos: vector
	local CamRight: vector
	local CamUp: vector
	local CamLook: vector
	local FocalLength: number
	local HalfWidth: number
	local HalfHeight: number

	if MainRenderer.CameraFrame and MainRenderer.CameraFrame.FocalLength > 0 then
		local Frame = MainRenderer.CameraFrame
		CamPos = Frame.Pos
		CamRight = Frame.Right
		CamUp = Frame.Up
		CamLook = Frame.Look
		FocalLength = Frame.FocalLength
		HalfWidth = Frame.HalfWidth
		HalfHeight = Frame.HalfHeight
	else
		local CamObj = CameraService.GetActiveCamera()
		local CamCF = CamObj.CameraCFrame
		local Pos, Right, Up, Look = CamCF.Position, CamCF.RightVector, CamCF.UpVector, CamCF.LookVector
		CamPos = vector.create(Pos.X, Pos.Y, Pos.Z)
		CamRight = vector.create(Right.X, Right.Y, Right.Z)
		CamUp = vector.create(Up.X, Up.Y, Up.Z)
		CamLook = vector.create(Look.X, Look.Y, Look.Z)
		local ComputedFocal = RenderMath.GetProjectionParameters(CamObj.CameraFOV, Width, Height)
		FocalLength = ComputedFocal
		HalfWidth = Width * 0.5
		HalfHeight = Height * 0.5
	end

	local SourceList = CustomOopList or OopListModule.OopList
	local VisibleCount = 0

	for _, Obj in pairs(SourceList) do
		if type(Obj) ~= "table" or type(Obj.IsRenderable) ~= "function" or not Obj:IsRenderable() then
			continue
		end

		local TextureBuf: buffer? = Obj:GetTextureBuffer()
		if not TextureBuf then
			local TextureId = if type(Obj.GetTextureId) == "function" then Obj:GetTextureId() else 0
			if TextureId > 0 then
				TextureBuf = TextureTable.GetTextureBuffer(TextureId)
			end
		end
		if not TextureBuf then
			continue
		end

		local WorldPos: Vector3 = Obj.Position
		local Size: Vector3 = Obj.Size
		if Size.X <= 0 or Size.Y <= 0 then
			continue
		end

		local Rel = vector.create(WorldPos.X, WorldPos.Y, WorldPos.Z) - CamPos
		local CenterZ = vector.dot(Rel, CamLook)
		if CenterZ < NEAR_CLIP or CenterZ > FAR_CLIP then
			continue
		end

		local CenterX = vector.dot(Rel, CamRight)
		local CenterY = vector.dot(Rel, CamUp)
		local InvZ = 1 / CenterZ
		local Scale = InvZ * FocalLength

		local ScreenCenterX = CenterX * Scale + HalfWidth
		local ScreenCenterY = -CenterY * Scale + HalfHeight

		local HalfScreenW = (Size.X * 0.5) * Scale
		local HalfScreenH = (Size.Y * 0.5) * Scale

		if Obj.BillboardMode == "Cylindrical" then
			local UpDot = math.max(0.25, math.abs(CamUp.y))
			HalfScreenH *= UpDot
		end

		local QuadLeft = ScreenCenterX - HalfScreenW
		local QuadRight = ScreenCenterX + HalfScreenW
		local QuadTop = ScreenCenterY - HalfScreenH
		local QuadBottom = ScreenCenterY + HalfScreenH

		local MinX = math.max(0, math.floor(QuadLeft))
		local MaxX = math.min(MaxW, math.floor(QuadRight))
		local MinY = math.max(0, math.floor(QuadTop))
		local MaxY = math.min(MaxH, math.floor(QuadBottom))

		if MinX > MaxX or MinY > MaxY then
			continue
		end

		local QuadW = QuadRight - QuadLeft
		local QuadH = QuadBottom - QuadTop
		if QuadW <= 1e-3 or QuadH <= 1e-3 then
			continue
		end

		VisibleCount += 1
		local Slot = GetOrCreateQuadSlot(VisibleCount)
		local Tint: Color3 = Obj.Color or Color3.new(1, 1, 1)

		Slot.InvZ = InvZ
		Slot.MinX = MinX
		Slot.MaxX = MaxX
		Slot.MinY = MinY
		Slot.MaxY = MaxY
		Slot.QuadLeft = QuadLeft
		Slot.QuadTop = QuadTop
		Slot.InvQuadW = 1 / QuadW
		Slot.InvQuadH = 1 / QuadH
		Slot.TextureBuf = TextureBuf
		Slot.TintR = Tint.R
		Slot.TintG = Tint.G
		Slot.TintB = Tint.B
		Slot.FlipX = Obj.FlipX == true
		Slot.AlphaCutoff = if type(Obj.AlphaCutoff) == "number" then Obj.AlphaCutoff else 128

		VisibleQuads[VisibleCount] = Slot
	end

	for ClearIdx = VisibleCount + 1, #VisibleQuads do
		VisibleQuads[ClearIdx] = nil
	end

	-- Front-to-back sort (larger InvZ = closer) maximizes early-Z rejection when sprites overlap.
	if VisibleCount > 1 then
		table.sort(VisibleQuads, function(A: ProjectedQuad, B: ProjectedQuad): boolean
			return A.InvZ > B.InvZ
		end)
	end

	for Idx = 1, VisibleCount do
		RasterizeBillboardQuad(PixelBuf, ZBuf, Width, VisibleQuads[Idx])
	end

	self.LastCompositedFrame = MainRenderer.CurrentFrame
	self.LastDrawnCount = VisibleCount
	return VisibleCount
end

--[=[
	Explicitly composites billboard quads onto MainRenderer's shared PixelBuffer & ZBuffer and uploads
	if this frame hasn't already been composited via MainRenderer.OnFrameComplete.
	@param MainRenderer RendererLike? -- Main 3D Renderer (defaults to BoundRenderer).
	@param CustomOopList { any }? -- Optional override list.
	@return number -- Number of billboard quads drawn.
]=]
function QuadRenderer:DrawFrame(MainRenderer: RendererLike?, CustomOopList: { any }?): number
	local Target = MainRenderer or self.BoundRenderer
	if not Target or Target.FrameInFlight then
		return self.LastDrawnCount
	end

	if self.LastCompositedFrame == Target.CurrentFrame then
		return self.LastDrawnCount
	end

	local Drawn = self:Composite(Target, CustomOopList)
	if Drawn > 0 and Target.EditableImage and Target.PixelBuffer then
		local Width = Target.ActiveFrameWidth > 0 and Target.ActiveFrameWidth or Target.Width
		local Height = Target.ActiveFrameHeight > 0 and Target.ActiveFrameHeight or Target.Height
		Target.EditableImage:WritePixelsBuffer(Vector2.zero, Vector2.new(Width, Height), Target.PixelBuffer)
	end

	return Drawn
end

function QuadRenderer:Destroy()
	self.Initialized = false
	if self.BoundRenderer and self.BoundRenderer.OnFrameComplete then
		self.BoundRenderer.OnFrameComplete = nil
	end
	self.BoundRenderer = nil
end

return QuadRenderer
