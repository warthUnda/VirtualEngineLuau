--!strict
--!native
--!optimize 2

--[=[
	@class BufferHelper
	Framebuffer allocation, zero-filled clear template for `WritePixelsBuffer`,
	viewport/scale clamping, and display upload helpers.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const ConfigsFolder = SharedFolder:WaitForChild("Configs")

-- Libraries --
const RenderConfig = require(ConfigsFolder:WaitForChild("RenderConfig"))

-- Configs --
const DEFAULT_WIDTH = RenderConfig.RenderWidth :: number
const DEFAULT_HEIGHT = RenderConfig.RenderHeight :: number
const UPSCALE_HYSTERESIS_PX = RenderConfig.UpscaleHysteresisPixels :: number

-- Variables --
local ClearTemplateSize = 0 :: number
local ClearPixelTemplate: buffer? = nil

-- Tables --
local BufferHelper = {}

-- Functions --
-- ============================================================================
-- 1. FRAME CLEAR & BUFFER ALLOCATION
-- ============================================================================

--[=[
	Ensures a zero-initialized transparent clear buffer of at least `ByteLength` bytes
	for `EditableImage:WritePixelsBuffer` empty-scene clears.
	@param ByteLength number -- Total required byte capacity.
	@return buffer -- Zero-initialized transparent pixel buffer.
]=]
function BufferHelper.EnsureClearTemplate(ByteLength: number): buffer
	if ClearTemplateSize < ByteLength then
		ClearPixelTemplate = buffer.create(ByteLength)
		ClearTemplateSize = ByteLength
	end
	return ClearPixelTemplate :: buffer
end

--[=[
	Ensures the synchronous RGBA pixel and Z-buffer pair matches the required byte length.
	@param State any -- Renderer instance state.
	@param ByteLength number -- Required byte capacity (`Width * Height * 4`).
	@return (buffer, buffer) -- Pixel buffer and depth buffer.
]=]
function BufferHelper.EnsureFrameBuffers(State: any, ByteLength: number): (buffer, buffer)
	if State.PixelBuffer == nil or State.ZBuffer == nil or State.SyncFrameBufferBytes ~= ByteLength then
		State.PixelBuffer = buffer.create(ByteLength)
		State.ZBuffer = buffer.create(ByteLength)
		State.SyncFrameBufferBytes = ByteLength
	end
	return State.PixelBuffer :: buffer, State.ZBuffer :: buffer
end

-- ============================================================================
-- 2. VIEWPORT & DISPLAY SYNC
-- ============================================================================

--[=[
	Synchronizes `ImageLabel.ImageRectSize` with the active logical render resolution.
	@param State any -- Renderer instance state.
]=]
function BufferHelper.SyncImageLabelRect(State: any)
	const ActiveLabel = State.ImageLabel :: ImageLabel?
	const ActiveImageSize = State.ImageSize :: Vector2
	if ActiveLabel and ActiveLabel.ImageRectSize ~= ActiveImageSize then
		ActiveLabel.ImageRectOffset = Vector2.zero
		ActiveLabel.ImageRectSize = ActiveImageSize
	end
end

--[=[
	Clamps render dimensions to viewport aspect ratio and dynamic resolution scale.
	@param State any -- Renderer instance state.
	@param ActiveCamera Camera? -- Active workspace camera for viewport aspect ratio.
]=]
function BufferHelper.SyncViewportAndScale(State: any, ActiveCamera: Camera?)
	if State.FrameInFlight then
		return
	end

	const CeilingW = math.min(State.BaseWidth, DEFAULT_WIDTH) :: number
	const CeilingH = math.min(State.BaseHeight, DEFAULT_HEIGHT) :: number
	local AspectW = CeilingW :: number
	local AspectH = CeilingH :: number
	if State.MatchViewportAspect and ActiveCamera ~= nil then
		const ViewportSize = ActiveCamera.ViewportSize
		if ViewportSize.X > 1 and ViewportSize.Y > 1 then
			const ViewportAspect = ViewportSize.X / ViewportSize.Y :: number
			if ViewportAspect >= (CeilingW / CeilingH) then
				AspectH = math.max(1, math.round(CeilingW / ViewportAspect))
			else
				AspectW = math.max(1, math.round(CeilingH * ViewportAspect))
			end
		end
	end

	local Scale = State.ResolutionScale :: number
	const ScaleProvider = State.ResolutionScaleProvider :: (() -> number)?
	if ScaleProvider ~= nil then
		Scale = ScaleProvider()
	end
	Scale = math.clamp(Scale, 0.2, 1)

	const DesiredW = math.clamp(math.floor(AspectW * Scale + 0.5), 1, CeilingW) :: number
	const DesiredH = math.clamp(math.floor(AspectH * Scale + 0.5), 1, CeilingH) :: number
	const CurW: number, CurH: number = State.Width, State.Height
	if DesiredW == CurW and DesiredH == CurH then
		return
	end

	const IsUpscaling = DesiredW > CurW or DesiredH > CurH
	const AtCeiling = DesiredW == AspectW and DesiredH == AspectH
	if IsUpscaling and not AtCeiling then
		if math.abs(DesiredW - CurW) < UPSCALE_HYSTERESIS_PX and math.abs(DesiredH - CurH) < UPSCALE_HYSTERESIS_PX then
			return
		end
	end

	State.Width = DesiredW
	State.Height = DesiredH
	State.ImageSize = Vector2.new(DesiredW, DesiredH)
	State.PrevDirtyMinY = 0
	State.PrevDirtyMaxY = DesiredH - 1
	buffer.fill(State.RowWorkDiff, 0, 0, (DesiredH + 1) * 4)
end

-- ============================================================================
-- 3. DISPLAY CLEAR & SYNC UPLOAD
-- ============================================================================

--[=[
	Clears dirty rows (parallel mode) or the full synchronous buffer when the scene is empty.
	@param State any -- Renderer instance state.
	@param Width number -- Active frame width.
	@param Height number -- Active frame height.
	@param WorkersReady boolean -- Whether parallel workers are active.
]=]
function BufferHelper.ClearDisplay(State: any, Width: number, Height: number, WorkersReady: boolean)
	const ActiveImg = State.EditableImage :: EditableImage?
	if WorkersReady then
		if ActiveImg ~= nil then
			const DirtyMin = math.max(0, State.PrevDirtyMinY :: number) :: number
			const DirtyMax = math.min(Height - 1, State.PrevDirtyMaxY :: number) :: number
			if DirtyMin <= DirtyMax then
				const DirtyRows = DirtyMax - DirtyMin + 1 :: number
				ActiveImg:WritePixelsBuffer(
					Vector2.new(0, DirtyMin),
					Vector2.new(Width, DirtyRows),
					BufferHelper.EnsureClearTemplate(DirtyRows * Width * 4)
				)
			end
		end
		State.PrevDirtyMinY = Height
		State.PrevDirtyMaxY = -1
		return
	end

	const ByteLength = Width * Height * 4 :: number
	const ClearBuf: buffer, ClearZBuf: buffer = BufferHelper.EnsureFrameBuffers(State, ByteLength)
	buffer.fill(ClearBuf, 0, 0, ByteLength)
	buffer.fill(ClearZBuf, 0, 0, ByteLength)
	if ActiveImg ~= nil then
		ActiveImg:WritePixelsBuffer(Vector2.zero, State.ImageSize, ClearBuf)
	end
	State.PrevDirtyMinY = 0
	State.PrevDirtyMaxY = Height - 1
end

--[=[
	Uploads a synchronously rasterized pixel buffer to `EditableImage` and marks all rows dirty.
	@param State any -- Renderer instance state.
	@param PixelBuffer buffer -- Full-frame RGBA pixel buffer.
	@param Height number -- Active frame height.
]=]
function BufferHelper.UploadSyncBuffer(State: any, PixelBuffer: buffer, Height: number)
	const ActiveImg = State.EditableImage :: EditableImage?
	if ActiveImg ~= nil then
		ActiveImg:WritePixelsBuffer(Vector2.zero, State.ImageSize, PixelBuffer)
	end
	BufferHelper.SyncImageLabelRect(State)
	State.PrevDirtyMinY = 0
	State.PrevDirtyMaxY = Height - 1
end

return BufferHelper
