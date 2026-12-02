--!strict
--!native
--!optimize 2

--[=[
	@class Rasterizer
	Tile + billboard sprite rasterization entrypoint exposed to `RendererFlow`.
	Executes Parallel Luau Actor tile bands, synchronous fallback rasterization,
	and empty-scene display clears.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const ConfigsFolder = SharedFolder:WaitForChild("Configs")
const RenderRoot = SharedFolder:WaitForChild("Systems"):WaitForChild("Render")

-- Libraries --
const RenderConfig = require(ConfigsFolder:WaitForChild("RenderConfig"))
const BufferHelper = require(script:WaitForChild("BufferHelper"))
const TileRasterizerMath = require(script:WaitForChild("TileRasterizerMath"))
const RasterInfoBuffer = require(script:WaitForChild("RasterInfoBuffer"))
const TextureTable = require(RenderRoot:WaitForChild("Texture"):WaitForChild("TextureTable"))
const QuadRenderer = require(RenderRoot:WaitForChild("QuadRenderer"))
const RenderWorkerGateway = require(script:WaitForChild("RenderWorkerGateway"))

-- Configs --
const TEXTURE_SIZE = RenderConfig.TextureSize :: number
const UNTEXTURED_STRIDE = RenderConfig.UntexturedBufferLayoutSize :: number
const TEXTURED_STRIDE = RenderConfig.RenderBufferLayoutSize :: number

-- Tables --
local Rasterizer = {
	AreWorkersReady = RenderWorkerGateway.AreWorkersReady,
	RasterizeBandDual = TileRasterizerMath.RasterizeBandDual,
	InfoBuffer = RasterInfoBuffer,
}

-- Functions --
-- ============================================================================
-- 1. RENDERERFLOW ENTRYPOINTS
-- ============================================================================

--[=[
	Clears dirty rows or the synchronous framebuffer when zero triangles and sprites are visible.
	@param State any -- Renderer instance state.
	@param Width number -- Active frame width.
	@param Height number -- Active frame height.
	@param WorkersReady boolean -- Whether parallel worker Actors are active.
]=]
function Rasterizer.ClearEmpty(State: any, Width: number, Height: number, WorkersReady: boolean)
	const UploadStart = os.clock() :: number
	BufferHelper.ClearDisplay(State, Width, Height, WorkersReady)
	State.QuadRenderer.LastCompositedFrame = State.CurrentFrame
	if State.OnFrameComplete then
		State.OnFrameComplete(State)
	end
	BufferHelper.SyncImageLabelRect(State)
	State.UploadCpuTime = os.clock() - UploadStart
	if State.OnControllerFeedback then
		State.OnControllerFeedback(State.LastGatherCpuTime + State.UploadCpuTime)
	end
end

--[=[
	Executes synchronous single-thread tile + sprite rasterization and uploads to `EditableImage`.
	@param State any -- Renderer instance state.
	@param UntexCount number -- Staged untextured triangle count.
	@param TexCount number -- Staged textured triangle count.
	@param SpriteSlice buffer -- Staged sprite record buffer.
	@param SpriteCount number -- Staged sprite count.
	@param Width number -- Active frame width.
	@param Height number -- Active frame height.
]=]
function Rasterizer.ExecuteSync(
	State: any,
	UntexCount: number,
	TexCount: number,
	SpriteSlice: buffer,
	SpriteCount: number,
	Width: number,
	Height: number
)
	const RasterStart = os.clock() :: number
	const SyncBuf: buffer, SyncZBuf: buffer = BufferHelper.EnsureFrameBuffers(State, Width * Height * 4)
	const TexBuffers = State.LoadedTextureBuffers or TextureTable.GetAllCachedBuffers()
	const BandInput = State.SyncBandInput
	BandInput.UntexBuf = State.StageOutput.UntexTris
	BandInput.UntexBytes = UntexCount * UNTEXTURED_STRIDE
	BandInput.TexBuf = State.StageOutput.TexTris
	BandInput.TexBytes = TexCount * TEXTURED_STRIDE
	BandInput.TextureBuffers = TexBuffers
	BandInput.TextureWidth = TEXTURE_SIZE
	BandInput.TextureHeight = TEXTURE_SIZE
	BandInput.ActiveWidth = Width
	BandInput.ActiveHeight = Height
	BandInput.BandPixelBuf = SyncBuf
	BandInput.BandZBuf = SyncZBuf
	BandInput.BandStartY = 0
	BandInput.BandEndY = Height - 1
	const RasterInfo = State.RasterInfo :: RasterInfoBuffer.InfoBuffer?
	if RasterInfo ~= nil then
		if RasterInfo.Height ~= Height then
			RasterInfoBuffer.Reset(RasterInfo, Height)
		end
		BandInput.BandInfoBuf = RasterInfo.RowWork
	else
		BandInput.BandInfoBuf = nil
	end
	TileRasterizerMath.RasterizeBandDual(BandInput)

	if SpriteCount > 0 then
		QuadRenderer.RasterizeSpriteBand(
			SyncBuf, SyncZBuf, Width, 0, Height - 1, SpriteSlice, SpriteCount, TexBuffers, TEXTURE_SIZE
		)
		if RasterInfo ~= nil then
			RasterInfoBuffer.AddSpriteBandWork(RasterInfo.RowWork, 0, Height - 1, SpriteSlice, SpriteCount)
		end
	end
	if RasterInfo ~= nil then
		RasterInfo.HasHistory = true
		RasterInfo.FrameId = State.CurrentFrame
	end
	State.QuadRenderer.LastCompositedFrame = State.CurrentFrame
	State.MaxWorkerCpuTime = os.clock() - RasterStart

	if State.OnFrameComplete then
		State.OnFrameComplete(State)
	end

	const UploadStart = os.clock() :: number
	BufferHelper.UploadSyncBuffer(State, SyncBuf, Height)
	State.UploadCpuTime = os.clock() - UploadStart
	if State.OnControllerFeedback then
		State.OnControllerFeedback(
			State.LastGatherCpuTime + State.MaxStageCpuTime + State.MaxWorkerCpuTime + State.UploadCpuTime
		)
	end
end

--[=[
	Dispatches ambassador-organized triangle slices and sprites across parallel Luau worker Actors.
	@param State any -- Renderer instance state containing organized worker slices & bands.
	@param FrameId number -- Active monotonic frame identifier.
	@param Width number -- Active frame width.
	@param Height number -- Active frame height.
	@param SpriteSlice buffer -- Staged sprite record buffer.
	@param SpriteCount number -- Staged sprite count.
]=]
function Rasterizer.ExecuteParallel(
	State: any,
	FrameId: number,
	Width: number,
	Height: number,
	SpriteSlice: buffer,
	SpriteCount: number
)
	RenderWorkerGateway.DispatchTileBands(
		State.WorkerActors,
		State.WorkerUntexSlices,
		State.WorkerUntexBytes,
		State.WorkerTexSlices,
		State.WorkerTexBytes,
		State.BandStarts,
		State.BandEnds,
		FrameId,
		Width,
		Height,
		SpriteSlice,
		SpriteCount
	)
end

return Rasterizer
