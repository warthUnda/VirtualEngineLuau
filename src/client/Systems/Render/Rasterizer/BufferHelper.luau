--!strict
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
	Ensures the synchronous half-height RGBA composite buffer and quarter-height field scratch/Z buffers match capacity.
	@param State any -- Renderer instance state.
	@param CompositeBytes number -- Required composite byte capacity (`Width * PackedHeight * 4`).
	@param FieldBytes number? -- Optional quarter-height field scratch/Z byte capacity (defaults to `CompositeBytes`).
	@return (buffer, buffer, buffer) -- `(CompositePixelBuf, FieldPixelBuf, FieldZBuf)`.
]=]
function BufferHelper.EnsureFrameBuffers(
	State: any,
	CompositeBytes: number,
	FieldBytes: number?
): (buffer, buffer, buffer)
	const TargetFieldBytes = (FieldBytes or CompositeBytes) :: number
	if State.PixelBuffer == nil or State.SyncFrameBufferBytes ~= CompositeBytes then
		State.PixelBuffer = buffer.create(CompositeBytes)
		State.SyncFrameBufferBytes = CompositeBytes
	end
	if
		State.ZBuffer == nil
		or State.FieldPixelBuffer == nil
		or State.SyncFieldBufferBytes ~= TargetFieldBytes
	then
		State.FieldPixelBuffer = buffer.create(TargetFieldBytes)
		State.ZBuffer = buffer.create(TargetFieldBytes)
		State.SyncFieldBufferBytes = TargetFieldBytes
	end
	return State.PixelBuffer :: buffer, State.ZBuffer :: buffer, State.FieldPixelBuffer :: buffer
end

--[=[
	Ensures a persistent half-height RGBA composite buffer (`Width * PackedHeight * 4`) for parallel temporal interlacing.
	@param State any -- Renderer instance state.
	@param Width number -- Active frame width in pixels.
	@param Height number -- Active logical frame height in pixels.
	@return buffer -- Persistent half-height composite pixel buffer.
]=]
function BufferHelper.EnsureCompositeBuffer(State: any, Width: number, Height: number): buffer
	const PackedHeight = math.max(1, Height // 2) :: number
	const ByteLength = (Width * PackedHeight * 4) :: number
	if State.CompositeBuffer == nil or State.CompositeBufferBytes ~= ByteLength then
		State.CompositeBuffer = buffer.create(ByteLength)
		State.CompositeBufferBytes = ByteLength
	end
	return State.CompositeBuffer :: buffer
end

--[=[
	Weaves a quarter-height interlaced field band (`FieldPhase` `0` -> `Y % 4 == 1`, `1` -> `Y % 4 == 3`)
	into the persistent half-height `CompositeBuf`. When `SeedOtherField` is true (first frame after
	init, clear, or resolution change), also seeds the paired opposite-field row so downscaling never
	flashes half the screen transparent.
	@param CompositeBuf buffer -- Persistent half-height RGBA composite buffer (`Width * PackedHeight * 4`).
	@param FieldBuf buffer -- Compact quarter-height band slice produced by `RasterizeBandDual`.
	@param ActiveWidth number -- Active logical frame width in pixels.
	@param BandStartY number -- Inclusive logical band start scanline.
	@param BandEndY number -- Inclusive logical band end scanline.
	@param FieldPhase number -- Active interlace field phase (`0` or `1`).
	@param SeedOtherField boolean? -- Duplicates each rendered row into its paired opposite-field slot when true.
]=]
function BufferHelper.WeaveInterlacedBand(
	CompositeBuf: buffer,
	FieldBuf: buffer,
	ActiveWidth: number,
	BandStartY: number,
	BandEndY: number,
	FieldPhase: number,
	SeedOtherField: boolean?
)
	if ActiveWidth <= 0 or BandStartY > BandEndY then
		return
	end
	const TargetRem = (if FieldPhase == 1 then 3 else 1) :: number
	const StartClamped = (if BandStartY > 0 then BandStartY else 0) :: number
	const FirstFieldY = (StartClamped + bit32.band(TargetRem - StartClamped, 3)) :: number
	const LastFieldY = (BandEndY - bit32.band(BandEndY - TargetRem, 3)) :: number
	if FirstFieldY > LastFieldY then
		return
	end

	const RowBytes = (ActiveWidth * 4) :: number
	const DstStep = (RowBytes * 2) :: number
	const SeedDelta = (if FieldPhase == 1 then -RowBytes else RowBytes) :: number
	const ShouldSeed = (SeedOtherField == true) :: boolean
	const FieldLen = buffer.len(FieldBuf) :: number
	const CompositeLen = buffer.len(CompositeBuf) :: number
	const FieldRows = (bit32.rshift(LastFieldY - FirstFieldY, 2) + 1) :: number
	local SrcOff = 0 :: number
	local DstOff = (bit32.rshift(FirstFieldY, 1) * RowBytes) :: number
	for _ = 1, FieldRows do
		if SrcOff + RowBytes > FieldLen or DstOff + RowBytes > CompositeLen then
			break
		end
		buffer.copy(CompositeBuf, DstOff, FieldBuf, SrcOff, RowBytes)
		if ShouldSeed then
			const NeighborOff = (DstOff + SeedDelta) :: number
			if NeighborOff >= 0 and NeighborOff + RowBytes <= CompositeLen then
				buffer.copy(CompositeBuf, NeighborOff, FieldBuf, SrcOff, RowBytes)
			end
		end
		SrcOff += RowBytes
		DstOff += DstStep
	end
end

-- ============================================================================
-- 2. VIEWPORT & DISPLAY SYNC
-- ============================================================================

--[=[
	Synchronizes `ImageLabel.ImageRectSize` with the active packed render resolution
	while leaving `ScanlineOverlay.TileSize` locked to `RenderConfig.ScanlineBandCount`.
	@param State any -- Renderer instance state.
]=]
function BufferHelper.SyncImageLabelRect(State: any)
	const ActiveLabel = State.ImageLabel :: ImageLabel?
	const ActiveImageSize = State.ImageSize :: Vector2
	if not ActiveLabel or ActiveLabel.ImageRectSize == ActiveImageSize then
		return
	end
	ActiveLabel.ImageRectOffset = Vector2.zero
	ActiveLabel.ImageRectSize = ActiveImageSize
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
	const ViewportSize = if State.MatchViewportAspect and ActiveCamera ~= nil then ActiveCamera.ViewportSize else nil
	if ViewportSize ~= nil and ViewportSize.X > 1 and ViewportSize.Y > 1 then
		const ViewportAspect = (ViewportSize.X / ViewportSize.Y) :: number
		if ViewportAspect >= (CeilingW / CeilingH) then
			AspectH = math.max(1, math.round(CeilingW / ViewportAspect))
		else
			AspectW = math.max(1, math.round(CeilingH * ViewportAspect))
		end
	end

	local Scale = State.ResolutionScale :: number
	const ScaleProvider = State.ResolutionScaleProvider :: (() -> number)?
	if ScaleProvider ~= nil then
		Scale = ScaleProvider()
	end
	Scale = math.clamp(Scale, 0.2, 1)

	const DesiredW = math.clamp(math.floor(AspectW * Scale + 0.5), 1, CeilingW) :: number
	const QuadCeilingH = (if CeilingH >= 4 then bit32.band(CeilingH, 0xFFFFFFFC) else CeilingH) :: number
	const DesiredH = (if QuadCeilingH >= 4
		then math.clamp(math.floor(AspectH * Scale * 0.25 + 0.5) * 4, 4, QuadCeilingH)
		elseif CeilingH >= 2 then math.clamp(math.floor(AspectH * Scale * 0.5 + 0.5) * 2, 2, bit32.band(CeilingH, 0xFFFFFFFE))
		else math.clamp(math.floor(AspectH * Scale + 0.5), 1, CeilingH)) :: number
	const CurW: number, CurH: number = State.Width, State.Height
	if DesiredW == CurW and DesiredH == CurH then
		return
	end

	const IsUpscaling = DesiredW > CurW or DesiredH > CurH
	const CeilingSnapH = (if AspectH >= 4 then bit32.band(AspectH, 0xFFFFFFFC) else AspectH) :: number
	const AtCeiling = DesiredW == AspectW and DesiredH >= CeilingSnapH
	if
		IsUpscaling
		and not AtCeiling
		and math.abs(DesiredW - CurW) < UPSCALE_HYSTERESIS_PX
		and math.abs(DesiredH - CurH) < UPSCALE_HYSTERESIS_PX
	then
		return
	end

	State.Width = DesiredW
	State.Height = DesiredH
	State.ImageSize = Vector2.new(DesiredW, math.max(1, DesiredH // 2))
	State.PrevDirtyMinY = 0
	State.PrevDirtyMaxY = DesiredH - 1
	State.CompositeBuffer = nil
	State.CompositeBufferBytes = 0
	State.CompositeNeedsSeed = true
	State.PixelBuffer = nil
	State.SyncFrameBufferBytes = 0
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
	State.CompositeNeedsSeed = true
	const ActiveImg = State.EditableImage :: EditableImage?
	if not WorkersReady then
		const PackedHeight = math.max(1, Height // 2) :: number
		const ByteLength = (Width * PackedHeight * 4) :: number
		const ClearBuf: buffer, ClearZBuf: buffer = BufferHelper.EnsureFrameBuffers(State, ByteLength)
		buffer.fill(ClearBuf, 0, 0, ByteLength)
		buffer.fill(ClearZBuf, 0, 0, ByteLength)
		if ActiveImg ~= nil then
			ActiveImg:WritePixelsBuffer(Vector2.zero, State.ImageSize, ClearBuf)
		end
		State.PrevDirtyMinY = 0
		State.PrevDirtyMaxY = Height - 1
		return
	end

	if State.CompositeBuffer ~= nil and (State.CompositeBufferBytes or 0) > 0 then
		buffer.fill(State.CompositeBuffer, 0, 0, State.CompositeBufferBytes)
	end
	if ActiveImg ~= nil then
		const DirtyMin = math.max(0, State.PrevDirtyMinY :: number) :: number
		const DirtyMax = math.min(Height - 1, State.PrevDirtyMaxY :: number) :: number
		const FirstOddY = bit32.bor(DirtyMin, 1) :: number
		const LastOddY = (if bit32.band(DirtyMax, 1) == 1 then DirtyMax else DirtyMax - 1) :: number
		if FirstOddY <= LastOddY then
			const PackedStartY = bit32.rshift(FirstOddY, 1) :: number
			const PackedRows = (bit32.rshift(LastOddY - FirstOddY, 1) + 1) :: number
			ActiveImg:WritePixelsBuffer(
				Vector2.new(0, PackedStartY),
				Vector2.new(Width, PackedRows),
				BufferHelper.EnsureClearTemplate(PackedRows * Width * 4)
			)
		end
	end
	State.PrevDirtyMinY = Height
	State.PrevDirtyMaxY = -1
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
