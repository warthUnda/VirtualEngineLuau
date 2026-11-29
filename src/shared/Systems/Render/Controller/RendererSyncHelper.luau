--!strict
--!native
--!optimize 2

--[=[
	@class RendererSyncHelper
	Camera/light synchronization, viewport-aspect + dynamic-scale resolution clamping,
	dirty-sky empty-scene clear, and synchronous single-thread fallback rasterization.
]=]

const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const ConfigsFolder = SharedFolder:WaitForChild("Configs")
const RenderRoot = SharedFolder:WaitForChild("Systems"):WaitForChild("Render")
const CoreFolder = RenderRoot:WaitForChild("Core")

const RenderConfig = require(ConfigsFolder:WaitForChild("RenderConfig"))
const Night = require(game:GetService("ReplicatedStorage"):WaitForChild("Shared"):WaitForChild("SubSystems"):WaitForChild("Night"))
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const BufferHelper = require(CoreFolder:WaitForChild("BufferHelper"))
const RenderMath = require(CoreFolder:WaitForChild("RenderMath"))
const TileRasterizerMath = require(CoreFolder:WaitForChild("TileRasterizerMath"))
const TextureTable = require(RenderRoot:WaitForChild("Texture"):WaitForChild("TextureTable"))
const QuadRenderer = require(RenderRoot:WaitForChild("QuadRenderer"))
const RenderEntityStageHelper = require(script.Parent:WaitForChild("RenderEntityStageHelper"))
const Shadows = require(script.Parent:WaitForChild("Shadows"))

const DEFAULT_WIDTH = RenderConfig.RenderWidth :: number
const DEFAULT_HEIGHT = RenderConfig.RenderHeight :: number
const TEXTURE_SIZE = RenderConfig.TextureSize :: number
const UNTEXTURED_STRIDE = RenderConfig.UntexturedBufferLayoutSize :: number
const TEXTURED_STRIDE = RenderConfig.RenderBufferLayoutSize :: number
const UPSCALE_HYSTERESIS_PX = (RenderConfig.UpscaleHysteresisPixels or 8) :: number

local RendererSyncHelper = {}

local function ensureFrameBuffers(Self: any, ByteLength: number): (buffer, buffer)
	if Self.PixelBuffer == nil or Self.ZBuffer == nil or Self.SyncFrameBufferBytes ~= ByteLength then
		const NewPixelBuf, NewZBuf = buffer.create(ByteLength), buffer.create(ByteLength)
		Self.PixelBuffer, Self.ZBuffer = NewPixelBuf, NewZBuf
		Self.SyncFrameBuffer, Self.SyncFrameBufferBytes = NewPixelBuf, ByteLength
	end
	return Self.PixelBuffer :: buffer, Self.ZBuffer :: buffer
end

function RendererSyncHelper.SyncImageLabelRect(Self: any)
	const ActiveLabel = Self.ImageLabel :: ImageLabel?
	const ActiveImageSize = Self.ImageSize :: Vector2
	if ActiveLabel and ActiveLabel.ImageRectSize ~= ActiveImageSize then
		ActiveLabel.ImageRectOffset = Vector2.zero
		ActiveLabel.ImageRectSize = ActiveImageSize
	end
end

function RendererSyncHelper.SyncCameraCache(
	Self: any,
	CameraCFrame: CFrame,
	CameraFOV: number,
	Width: number,
	Height: number
)
	const CamFrame = Self.CameraFrame
	if Self.CachedCameraCFrame ~= CameraCFrame then
		Self.CachedCameraCFrame = CameraCFrame
		const Pos, Right, Up, Look =
			CameraCFrame.Position, CameraCFrame.RightVector, CameraCFrame.UpVector, CameraCFrame.LookVector
		const PosVec = vector.create(Pos.X, Pos.Y, Pos.Z)
		Self.CachedCameraPosVec = PosVec
		CamFrame.Pos = PosVec
		CamFrame.Right = vector.create(Right.X, Right.Y, Right.Z)
		CamFrame.Up = vector.create(Up.X, Up.Y, Up.Z)
		CamFrame.Look = vector.create(Look.X, Look.Y, Look.Z)
		CamFrame.CamColX = vector.create(Right.X, Up.X, Look.X)
		CamFrame.CamColY = vector.create(Right.Y, Up.Y, Look.Y)
		CamFrame.CamColZ = vector.create(Right.Z, Up.Z, Look.Z)
	end

	if Self.CachedCameraFOV ~= CameraFOV or Self.CachedProjWidth ~= Width or Self.CachedProjHeight ~= Height then
		const FocalLength: number, GuardX: number, GuardY: number =
			RenderMath.GetProjectionParameters(CameraFOV, Width, Height)
		Self.CachedCameraFOV, Self.CachedProjWidth, Self.CachedProjHeight = CameraFOV, Width, Height
		Self.CachedFocalLength = FocalLength
		CamFrame.FocalLength, CamFrame.GuardBandX, CamFrame.GuardBandY = FocalLength, GuardX, GuardY
		CamFrame.Width, CamFrame.Height = Width, Height
		CamFrame.HalfWidth, CamFrame.HalfHeight = Width * 0.5, Height * 0.5
		CamFrame.PlaneLeft, CamFrame.PlaneRight = vector.create(1, 0, GuardX), vector.create(-1, 0, GuardX)
		CamFrame.PlaneBottom, CamFrame.PlaneTop = vector.create(0, 1, GuardY), vector.create(0, -1, GuardY)
	end

	Night.WriteLight(CamFrame)
end

function RendererSyncHelper.SyncViewportAndScale(Self: any, ActiveCamera: Camera?)
	if Self.FrameInFlight then
		return
	end

	const CeilingW, CeilingH = math.min(Self.BaseWidth, DEFAULT_WIDTH), math.min(Self.BaseHeight, DEFAULT_HEIGHT)
	local AspectW, AspectH = CeilingW, CeilingH
	if Self.MatchViewportAspect and ActiveCamera ~= nil then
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

	local Scale = (Self.ResolutionScale or 1) :: number
	const ScaleProvider = Self.ResolutionScaleProvider :: (() -> number)?
	if ScaleProvider ~= nil then
		Scale = ScaleProvider()
	end
	Scale = math.clamp(Scale, 0.2, 1)

	const DesiredW = math.clamp(math.floor(AspectW * Scale + 0.5), 1, CeilingW) :: number
	const DesiredH = math.clamp(math.floor(AspectH * Scale + 0.5), 1, CeilingH) :: number
	const CurW: number, CurH: number = Self.Width, Self.Height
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

	Self.Width, Self.Height = DesiredW, DesiredH
	Self.ImageSize = Vector2.new(DesiredW, DesiredH)
	Self.CachedProjWidth, Self.CachedProjHeight = -1, -1
	Self.PrevDirtyMinY, Self.PrevDirtyMaxY = 0, DesiredH - 1
	buffer.fill(Self.RowWorkDiff, 0, 0, (DesiredH + 1) * 4)
end

function RendererSyncHelper.UploadEmptySceneClear(Self: any, Width: number, Height: number, WorkersReady: boolean)
	const UploadStart = os.clock() :: number
	const ActiveImg = Self.EditableImage :: EditableImage?
	if WorkersReady then
		if ActiveImg ~= nil then
			const DirtyMin = math.max(0, Self.PrevDirtyMinY :: number) :: number
			const DirtyMax = math.min(Height - 1, Self.PrevDirtyMaxY :: number) :: number
			if DirtyMin <= DirtyMax then
				const DirtyRows = DirtyMax - DirtyMin + 1 :: number
				ActiveImg:WritePixelsBuffer(
					Vector2.new(0, DirtyMin),
					Vector2.new(Width, DirtyRows),
					BufferHelper.EnsureClearTemplate(DirtyRows * Width * 4)
				)
			end
		end
		Self.PrevDirtyMinY, Self.PrevDirtyMaxY = Height, -1
	else
		const ByteLength = Width * Height * 4 :: number
		const ClearBuf, ClearZBuf = ensureFrameBuffers(Self, ByteLength)
		buffer.copy(ClearBuf, 0, BufferHelper.EnsureClearTemplate(ByteLength), 0, ByteLength)
		buffer.fill(ClearZBuf, 0, 0, ByteLength)
		if ActiveImg ~= nil then
			ActiveImg:WritePixelsBuffer(Vector2.zero, Self.ImageSize, ClearBuf)
		end
		Self.PrevDirtyMinY, Self.PrevDirtyMaxY = 0, Height - 1
	end

	Self.QuadRenderer.LastCompositedFrame = Self.CurrentFrame
	if Self.OnFrameComplete then
		Self.OnFrameComplete(Self)
	end
	RendererSyncHelper.SyncImageLabelRect(Self)
	Self.UploadCpuTime = os.clock() - UploadStart
	if Self.OnControllerFeedback then
		Self.OnControllerFeedback(Self.LastGatherCpuTime + Self.UploadCpuTime)
	end
end

function RendererSyncHelper.RasterizeSynchronously(
	Self: any,
	StageStorage: EcsTypes.EcsStorageTable,
	Storage: EcsTypes.EcsStorageTable,
	PackedCount: number,
	RawVisibleCount: number,
	SpriteSlice: buffer,
	SpriteCount: number,
	Width: number,
	Height: number
)
	const StageStart = os.clock() :: number
	local UntexCount, TexCount = 0, 0
	if PackedCount > 0 then
		UntexCount, TexCount = RenderEntityStageHelper.StageEntitiesDual(
			StageStorage, Self.CameraFrame, Self.StageScratch, Self.StageOutput, PackedCount
		)
		if Self.CullBvh ~= nil and RawVisibleCount > 0 then
			Shadows.Stage(Self.CullBvh, Storage, RawVisibleCount, Self.CameraFrame, Self.StageScratch, Self.StageOutput)
			UntexCount = Self.StageOutput.UntexCount
		end
	else
		Self.StageOutput.UntexCount, Self.StageOutput.TexCount = 0, 0
	end
	Self.MaxStageCpuTime = os.clock() - StageStart
	Self.LastStagedTriangleCount = UntexCount + TexCount

	const RasterStart = os.clock() :: number
	const SyncBuf, SyncZBuf = ensureFrameBuffers(Self, Width * Height * 4)
	const TexBuffers = Self.LoadedTextureBuffers or TextureTable.GetAllCachedBuffers()
	const BandInput = Self.SyncBandInput
	BandInput.UntexBuf, BandInput.UntexBytes = Self.StageOutput.UntexTris, UntexCount * UNTEXTURED_STRIDE
	BandInput.TexBuf, BandInput.TexBytes = Self.StageOutput.TexTris, TexCount * TEXTURED_STRIDE
	BandInput.TextureBuffers, BandInput.TextureWidth, BandInput.TextureHeight = TexBuffers, TEXTURE_SIZE, TEXTURE_SIZE
	BandInput.ActiveWidth, BandInput.ActiveHeight = Width, Height
	BandInput.BandPixelBuf, BandInput.BandZBuf = SyncBuf, SyncZBuf
	BandInput.BandStartY, BandInput.BandEndY = 0, Height - 1
	TileRasterizerMath.RasterizeBandDual(BandInput)

	if SpriteCount > 0 then
		QuadRenderer.RasterizeSpriteBand(
			SyncBuf, SyncZBuf, Width, 0, Height - 1, SpriteSlice, SpriteCount, TexBuffers, TEXTURE_SIZE
		)
	end
	Self.QuadRenderer.LastCompositedFrame = Self.CurrentFrame
	Self.MaxWorkerCpuTime = os.clock() - RasterStart

	if Self.OnFrameComplete then
		Self.OnFrameComplete(Self)
	end

	const UploadStart = os.clock() :: number
	const ActiveImg = Self.EditableImage :: EditableImage?
	if ActiveImg ~= nil then
		ActiveImg:WritePixelsBuffer(Vector2.zero, Self.ImageSize, SyncBuf)
	end
	RendererSyncHelper.SyncImageLabelRect(Self)
	Self.PrevDirtyMinY, Self.PrevDirtyMaxY = 0, Height - 1
	Self.UploadCpuTime = os.clock() - UploadStart
	if Self.OnControllerFeedback then
		Self.OnControllerFeedback(Self.LastGatherCpuTime + Self.MaxStageCpuTime + Self.MaxWorkerCpuTime + Self.UploadCpuTime)
	end
end

return RendererSyncHelper
