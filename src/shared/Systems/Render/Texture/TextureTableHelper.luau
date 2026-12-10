--!strict
--!optimize 2

--[=[
	@class TextureTableHelper
	Procedural built-in texture synthesis, nearest-neighbor RGBA resampling, and
	EditableImage asset decoding helpers for TextureTable.
]=]

const AssetService = game:GetService("AssetService") :: AssetService
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

const RenderConfig =
	require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Configs"):WaitForChild("RenderConfig"))

const TEXTURE_SIZE = RenderConfig.TextureSize :: number

-- Buffers
local ResampleSrcXBuf = buffer.create(TEXTURE_SIZE * 4) :: buffer
local ResampleSrcXCap = TEXTURE_SIZE :: number

local TextureTableHelper = {}

local function writeGreyTexel(Pixels: buffer, Offset: number, Shade: number)
	const Value = math.clamp(math.floor(Shade), 0, 255) :: number
	buffer.writeu8(Pixels, Offset, Value)
	buffer.writeu8(Pixels, Offset + 1, Value)
	buffer.writeu8(Pixels, Offset + 2, Value)
	buffer.writeu8(Pixels, Offset + 3, 255)
end

--[=[
	Synthesizes the built-in procedural 64x64 studs RGBA texture buffer.
	@return buffer
]=]
function TextureTableHelper.BuildStudsBuffer(): buffer
	const Pixels = buffer.create(TEXTURE_SIZE * TEXTURE_SIZE * 4)
	const Center = (TEXTURE_SIZE - 1) / 2 :: number
	const StudRadius = TEXTURE_SIZE * 0.32 :: number
	const ShadowWidth = TEXTURE_SIZE * 0.06 :: number

	for Y = 0, TEXTURE_SIZE - 1 do
		for X = 0, TEXTURE_SIZE - 1 do
			const OffsetX = X - Center :: number
			const OffsetY = Y - Center :: number
			const Distance = math.sqrt(OffsetX * OffsetX + OffsetY * OffsetY) :: number
			local Shade = 225 :: number

			if Distance <= StudRadius then
				const Lean = (-OffsetX - OffsetY) / (StudRadius * 2) :: number
				Shade = 238 + Lean * 24
			elseif Distance <= StudRadius + ShadowWidth then
				Shade = 170
			end

			if X == 0 or Y == 0 then
				Shade -= 25
			end

			writeGreyTexel(Pixels, (Y * TEXTURE_SIZE + X) * 4, Shade)
		end
	end

	return Pixels
end

--[=[
	Resamples an arbitrary RGBA pixel buffer to `TargetSize x TargetSize`.
	@param SourceBuffer buffer
	@param SourceWidth number
	@param SourceHeight number
	@param TargetSize number
	@return buffer
]=]
function TextureTableHelper.ResampleTextureBuffer(
	SourceBuffer: buffer,
	SourceWidth: number,
	SourceHeight: number,
	TargetSize: number
): buffer
	const SafeTargetSize = math.max(1, math.floor(TargetSize)) :: number
	const DestBuffer = buffer.create(SafeTargetSize * SafeTargetSize * 4) :: buffer
	if SourceWidth <= 0 or SourceHeight <= 0 or buffer.len(SourceBuffer) < SourceWidth * SourceHeight * 4 then
		return DestBuffer
	end
	if SourceWidth == SafeTargetSize and SourceHeight == SafeTargetSize then
		return SourceBuffer
	end

	const ScaleX = SourceWidth / SafeTargetSize :: number
	const ScaleY = SourceHeight / SafeTargetSize :: number
	if SafeTargetSize > ResampleSrcXCap then
		ResampleSrcXBuf = buffer.create(SafeTargetSize * 4)
		ResampleSrcXCap = SafeTargetSize
	end
	const SrcXOffBuf = ResampleSrcXBuf
	for DestX = 0, SafeTargetSize - 1 do
		buffer.writeu32(SrcXOffBuf, DestX * 4, math.min(SourceWidth - 1, math.floor(DestX * ScaleX)) * 4)
	end

	const UnrollLim = (SafeTargetSize - 4) * 4 :: number
	const LastByte = (SafeTargetSize - 1) * 4 :: number
	for DestY = 0, SafeTargetSize - 1 do
		const SourceY = math.min(SourceHeight - 1, math.floor(DestY * ScaleY)) :: number
		const SourceRowOffset = SourceY * SourceWidth * 4 :: number
		const DestRowOffset = DestY * SafeTargetSize * 4 :: number
		local XOff = 0 :: number
		while XOff <= UnrollLim do
			buffer.writeu32(DestBuffer, DestRowOffset + XOff, buffer.readu32(SourceBuffer, SourceRowOffset + buffer.readu32(SrcXOffBuf, XOff)))
			buffer.writeu32(DestBuffer, DestRowOffset + XOff + 4, buffer.readu32(SourceBuffer, SourceRowOffset + buffer.readu32(SrcXOffBuf, XOff + 4)))
			buffer.writeu32(DestBuffer, DestRowOffset + XOff + 8, buffer.readu32(SourceBuffer, SourceRowOffset + buffer.readu32(SrcXOffBuf, XOff + 8)))
			buffer.writeu32(DestBuffer, DestRowOffset + XOff + 12, buffer.readu32(SourceBuffer, SourceRowOffset + buffer.readu32(SrcXOffBuf, XOff + 12)))
			XOff += 16
		end
		while XOff <= LastByte do
			buffer.writeu32(DestBuffer, DestRowOffset + XOff, buffer.readu32(SourceBuffer, SourceRowOffset + buffer.readu32(SrcXOffBuf, XOff)))
			XOff += 4
		end
	end

	return DestBuffer
end

--[=[
	Decodes a Roblox asset URI into a resampled `TEXTURE_SIZE x TEXTURE_SIZE` RGBA buffer.
	@param RawUrl string
	@return buffer?
	@return boolean
]=]
function TextureTableHelper.DecodeRawUrl(RawUrl: string): (buffer?, boolean)
	if RawUrl == "" then
		return nil, false
	end
	const Success: boolean, LoadedResult: any = pcall(function()
		return AssetService:CreateEditableImageAsync(Content.fromUri(RawUrl))
	end)
	if not Success or not LoadedResult then
		return nil, false
	end
	const EditableImg = LoadedResult :: EditableImage
	const ImageSize = EditableImg.Size :: Vector2
	const RawPixels = EditableImg:ReadPixelsBuffer(Vector2.zero, ImageSize) :: buffer
	EditableImg:Destroy()
	return TextureTableHelper.ResampleTextureBuffer(RawPixels, ImageSize.X, ImageSize.Y, TEXTURE_SIZE), true
end

return TextureTableHelper
