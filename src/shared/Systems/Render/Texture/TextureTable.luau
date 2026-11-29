--!strict
--!native
--!optimize 2

--[=[
	@class TextureTable
	Central texture registry, URL translator, and RGBA buffer decoder/resampler.
	Maintains bidirectional ID/name/URL mappings, deduplicates URLs, and caches
	decoded 64x64 RGBA pixel buffers for the software renderer.
]=]

-- Services --
const AssetService = game:GetService("AssetService") :: AssetService
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Libraries --
const RenderConfig =
	require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Configs"):WaitForChild("RenderConfig"))

-- Configs --
const TEXTURE_SIZE = RenderConfig.TextureSize :: number
const MAX_TEXTURE_ID = RenderConfig.MaxTextureRegistryId :: number

-- The studs texture always lives in the last slot of the 8-bit id range.
const STUDS_TEXTURE_ID = MAX_TEXTURE_ID :: number

export type TextureEntry = {
	Id: number,
	Url: string,
	Name: string,
}

-- Variables --
local NextDynamicId = 1 :: number
local CacheVersion = 0 :: number

-- Tables --
local TextureTable = {}
TextureTable.Entries = {} :: { [number]: TextureEntry }
TextureTable.IdToName = {} :: { [number]: string }
TextureTable.NameToId = {} :: { [string]: number }
TextureTable.IdToUrl = {} :: { [number]: string }
TextureTable.UrlToId = {} :: { [string]: number }
TextureTable.CachedBuffers = {} :: { [number]: buffer }

-- Functions --
-- ============================================================================
-- 0. BUILT-IN PROCEDURAL TEXTURES
-- ============================================================================

--[=[
	Paints a single RGBA texel into a pixel buffer using a grey value.
	@param Pixels buffer -- Target RGBA buffer.
	@param Offset number -- Byte offset of the texel.
	@param Shade number -- Grey value, clamped to 0-255.
]=]
local function WriteGreyTexel(Pixels: buffer, Offset: number, Shade: number)
	const Value = math.clamp(math.floor(Shade), 0, 255)
	buffer.writeu8(Pixels, Offset, Value)
	buffer.writeu8(Pixels, Offset + 1, Value)
	buffer.writeu8(Pixels, Offset + 2, Value)
	buffer.writeu8(Pixels, Offset + 3, 255)
end

--[=[
	Builds the procedural studs texture: a light plate with one round raised stud in the
	middle. Light comes from the top-left so the stud looks slightly domed, and a darker
	ring around it fakes the shadow where the stud meets the plate.
	The texture is kept close to white so the part's own color tints it cleanly.
	@return buffer -- TEXTURE_SIZE x TEXTURE_SIZE RGBA buffer.
]=]
local function BuildStudsBuffer(): buffer
	const Pixels = buffer.create(TEXTURE_SIZE * TEXTURE_SIZE * 4)
	const Center = (TEXTURE_SIZE - 1) / 2 :: number
	const StudRadius = TEXTURE_SIZE * 0.32 :: number
	const ShadowWidth = TEXTURE_SIZE * 0.06 :: number

	for Y = 0, TEXTURE_SIZE - 1 do
		for X = 0, TEXTURE_SIZE - 1 do
			const OffsetX = X - Center :: number
			const OffsetY = Y - Center :: number
			const Distance = math.sqrt(OffsetX * OffsetX + OffsetY * OffsetY) :: number

			local Shade = 225 :: number -- flat plate

			if Distance <= StudRadius then
				-- Top of the stud, brighter toward the top-left.
				const Lean = (-OffsetX - OffsetY) / (StudRadius * 2) :: number
				Shade = 238 + Lean * 24
			elseif Distance <= StudRadius + ShadowWidth then
				-- Thin dark ring where the stud meets the plate.
				Shade = 170
			end

			-- Faint seam along the top and left edge so tiled studs read as separate tiles.
			if X == 0 or Y == 0 then
				Shade -= 25
			end

			WriteGreyTexel(Pixels, (Y * TEXTURE_SIZE + X) * 4, Shade)
		end
	end

	return Pixels
end

--[=[
	Registers the built-in textures that must always exist (currently just studs).
	Called once at load and again after ResetEntries, because that wipes every table.
]=]
local function RegisterBuiltInTextures()
	TextureTable.CachedBuffers[STUDS_TEXTURE_ID] = BuildStudsBuffer()
	TextureTable.IdToName[STUDS_TEXTURE_ID] = "studs"
	TextureTable.NameToId["studs"] = STUDS_TEXTURE_ID
	TextureTable.IdToUrl[STUDS_TEXTURE_ID] = "procedural://studs"
	TextureTable.UrlToId["procedural://studs"] = STUDS_TEXTURE_ID
	TextureTable.Entries[STUDS_TEXTURE_ID] = {
		Id = STUDS_TEXTURE_ID,
		Url = "procedural://studs",
		Name = "studs",
	}
end

RegisterBuiltInTextures()

-- ============================================================================
-- 1. URL NORMALIZATION, BUFFER RESAMPLING & EDITABLEIMAGE DECODING
-- ============================================================================

--[=[
	Trims surrounding whitespace from a raw Roblox asset URL.
	@param RawUrl string -- Raw Roblox texture URL.
	@return string -- Normalized URL string.
]=]
function TextureTable.NormalizeUrl(RawUrl: string): string
	return (string.match(RawUrl, "^%s*(.-)%s*$") or "") :: string
end

--[=[
	Resamples a source RGBA pixel buffer to a square TargetSize x TargetSize buffer using nearest-neighbor sampling.
	@param SourceBuffer buffer -- Source RGBA pixel buffer.
	@param SourceWidth number -- Source image width in pixels.
	@param SourceHeight number -- Source image height in pixels.
	@param TargetSize number -- Target square texture size in texels.
	@return buffer -- Resampled RGBA pixel buffer.
]=]
function TextureTable.ResampleTextureBuffer(
	SourceBuffer: buffer,
	SourceWidth: number,
	SourceHeight: number,
	TargetSize: number
): buffer
	const SafeTargetSize = math.max(1, math.floor(TargetSize)) :: number
	const DestBuffer = buffer.create(SafeTargetSize * SafeTargetSize * 4) :: buffer
	if
		typeof(SourceBuffer) ~= "buffer"
		or SourceWidth <= 0
		or SourceHeight <= 0
		or buffer.len(SourceBuffer) < SourceWidth * SourceHeight * 4
	then
		return DestBuffer
	end
	if SourceWidth == SafeTargetSize and SourceHeight == SafeTargetSize then
		return SourceBuffer
	end

	const ScaleX = SourceWidth / SafeTargetSize :: number
	const ScaleY = SourceHeight / SafeTargetSize :: number

	for DestY = 0, SafeTargetSize - 1 do
		const SourceY = math.min(SourceHeight - 1, math.floor(DestY * ScaleY)) :: number
		const SourceRowOffset = SourceY * SourceWidth * 4 :: number
		const DestRowOffset = DestY * SafeTargetSize * 4 :: number

		for DestX = 0, SafeTargetSize - 1 do
			const SourceX = math.min(SourceWidth - 1, math.floor(DestX * ScaleX)) :: number
			const Texel = buffer.readu32(SourceBuffer, SourceRowOffset + SourceX * 4) :: number
			buffer.writeu32(DestBuffer, DestRowOffset + DestX * 4, Texel)
		end
	end

	return DestBuffer
end

--[=[
	Decodes a raw Roblox texture URL into a 64x64 RGBA buffer using the renderer's EditableImage pipeline.
	@param RawUrl string -- Raw Roblox asset URL.
	@return (buffer?, boolean) -- Decoded 64x64 RGBA buffer (or nil if empty/failed), and true if decoded.
]=]
function TextureTable.DecodeRawUrl(RawUrl: string): (buffer?, boolean)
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
	return TextureTable.ResampleTextureBuffer(RawPixels, ImageSize.X, ImageSize.Y, TEXTURE_SIZE), true
end

-- ============================================================================
-- 2. DEDUPLICATED TEXTURE REGISTRY & ID/NAME/BUFFER TRANSLATION
-- ============================================================================

--[=[
	Clears all dynamic entries from TextureTable before scanning Workspace decals.
	The built-in studs texture is put straight back afterwards.
]=]
function TextureTable.ResetEntries()
	table.clear(TextureTable.Entries)
	table.clear(TextureTable.IdToName)
	table.clear(TextureTable.NameToId)
	table.clear(TextureTable.IdToUrl)
	table.clear(TextureTable.UrlToId)
	table.clear(TextureTable.CachedBuffers)
	NextDynamicId = 1
	RegisterBuiltInTextures()
	CacheVersion += 1
end

--[=[
	Registers a texture URL into TextureTable, ignoring empty or duplicate URLs, and optionally caches its 64x64 buffer.
	@param RawUrl string -- Raw Roblox Decal.Texture URL.
	@param TextureName string? -- Optional human-readable name for the translator table.
	@param DecodeNow boolean? -- Whether to immediately decode via AssetService (defaults to true).
	@return (number, boolean) -- Assigned (or existing) TextureId, and true if newly registered.
]=]
function TextureTable.RegisterUrl(RawUrl: string, TextureName: string?, DecodeNow: boolean?): (number, boolean)
	const NormalizedUrl = TextureTable.NormalizeUrl(RawUrl)
	if NormalizedUrl == "" then
		return 0, false
	end

	const ExistingId = TextureTable.UrlToId[NormalizedUrl]
	if ExistingId then
		return ExistingId, false
	end

	const AssignedId = NextDynamicId :: number
	NextDynamicId += 1

	const ResolvedName = if TextureName and TextureName ~= "" then TextureName else ("Decal_" .. tostring(AssignedId))
	TextureTable.IdToName[AssignedId] = ResolvedName
	if not TextureTable.NameToId[ResolvedName] then
		TextureTable.NameToId[ResolvedName] = AssignedId
	end
	TextureTable.IdToUrl[AssignedId] = NormalizedUrl
	TextureTable.UrlToId[NormalizedUrl] = AssignedId
	TextureTable.Entries[AssignedId] = { Id = AssignedId, Url = NormalizedUrl, Name = ResolvedName }

	if DecodeNow ~= false then
		const DecodedBuffer = TextureTable.DecodeRawUrl(NormalizedUrl)
		if DecodedBuffer then
			TextureTable.CachedBuffers[AssignedId] = DecodedBuffer
			CacheVersion += 1
		end
	end

	return AssignedId, true
end

--[=[
	Registers and decodes a replicated TextureId + URL entry into TextureTable.CachedBuffers, skipping duplicates.
	@param TextureId number -- Replicated numeric TextureId.
	@param RawUrl string -- Raw Roblox Decal.Texture URL.
	@param TextureName string? -- Optional texture name.
	@return (buffer?, boolean) -- Cached 64x64 RGBA buffer (or nil), and true if newly decoded/updated.
]=]
function TextureTable.RegisterEntryWithId(
	TextureId: number,
	RawUrl: string,
	TextureName: string?
): (buffer?, boolean)
	if
		type(TextureId) ~= "number"
		or TextureId ~= TextureId
		or TextureId < 1
		or TextureId > MAX_TEXTURE_ID
		or TextureId % 1 ~= 0
		or type(RawUrl) ~= "string"
	then
		return nil, false
	end
	if TextureName ~= nil and type(TextureName) ~= "string" then
		TextureName = nil
	end

	const NormalizedUrl = TextureTable.NormalizeUrl(RawUrl)
	if NormalizedUrl == "" then
		return TextureTable.CachedBuffers[TextureId], false
	end
	if TextureTable.IdToUrl[TextureId] == NormalizedUrl and TextureTable.CachedBuffers[TextureId] then
		return TextureTable.CachedBuffers[TextureId], false
	end

	const ExistingUrlId = TextureTable.UrlToId[NormalizedUrl]
	if ExistingUrlId and TextureTable.CachedBuffers[ExistingUrlId] then
		const SharedBuffer = TextureTable.CachedBuffers[ExistingUrlId]
		TextureTable.IdToUrl[TextureId] = NormalizedUrl
		TextureTable.CachedBuffers[TextureId] = SharedBuffer
		const ResolvedSharedName = if TextureName and TextureName ~= ""
			then TextureName
			else (TextureTable.IdToName[TextureId] or ("Decal_" .. tostring(TextureId)))
		if TextureName and TextureName ~= "" then
			TextureTable.IdToName[TextureId] = TextureName
			if not TextureTable.NameToId[TextureName] then
				TextureTable.NameToId[TextureName] = TextureId
			end
		end
		TextureTable.Entries[TextureId] = { Id = TextureId, Url = NormalizedUrl, Name = ResolvedSharedName }
		CacheVersion += 1
		return SharedBuffer, true
	end

	const ResolvedName = if TextureName and TextureName ~= "" then TextureName else ("Decal_" .. tostring(TextureId))
	TextureTable.IdToName[TextureId] = ResolvedName
	if not TextureTable.NameToId[ResolvedName] then
		TextureTable.NameToId[ResolvedName] = TextureId
	end
	TextureTable.IdToUrl[TextureId] = NormalizedUrl
	TextureTable.UrlToId[NormalizedUrl] = TextureId
	TextureTable.Entries[TextureId] = { Id = TextureId, Url = NormalizedUrl, Name = ResolvedName }
	if TextureId >= NextDynamicId then
		NextDynamicId = TextureId + 1
	end

	const DecodedBuffer = TextureTable.DecodeRawUrl(NormalizedUrl)
	if DecodedBuffer then
		TextureTable.CachedBuffers[TextureId] = DecodedBuffer
		CacheVersion += 1
		return DecodedBuffer, true
	end
	return nil, false
end

--[=[
	Returns a sorted array of all currently registered TextureEntry records from TextureTable.Entries.
	@return { TextureEntry } -- Sorted list of registered texture entries.
]=]
function TextureTable.ExportEntries(): { TextureEntry }
	const Exported = {} :: { TextureEntry }
	for _, Entry: TextureEntry in pairs(TextureTable.Entries) do
		table.insert(Exported, Entry)
	end
	table.sort(Exported, function(A: TextureEntry, B: TextureEntry): boolean
		return A.Id < B.Id
	end)
	return Exported
end

--[=[
	Returns a sorted array of all currently registered TextureIds in TextureTable.
	@return { number } -- Sorted list of registered numeric TextureIds.
]=]
function TextureTable.GetRegisteredIds(): { number }
	const Ids = {} :: { number }
	for TextureId in pairs(TextureTable.IdToName) do
		table.insert(Ids, TextureId)
	end
	table.sort(Ids)
	return Ids
end

--[=[
	Translates a numeric TextureId to its registered human-readable name.
	@param TextureId number -- Registered numeric TextureId.
	@return string -- Registered texture name, or empty string if unknown.
]=]
function TextureTable.TranslateIdToName(TextureId: number): string
	return TextureTable.IdToName[TextureId] or ""
end

--[=[
	Translates a registered texture name to its numeric TextureId.
	@param TextureName string -- Registered texture name.
	@return number -- Registered numeric TextureId, or 0 if unknown.
]=]
function TextureTable.TranslateNameToId(TextureName: string): number
	return TextureTable.NameToId[TextureName] or 0
end

--[=[
	Retrieves the cached 64x64 RGBA buffer for a registered TextureId.
	@param TextureId number -- Registered numeric TextureId.
	@return buffer? -- Cached RGBA buffer, or nil if not decoded.
]=]
function TextureTable.GetTextureBuffer(TextureId: number): buffer?
	return TextureTable.CachedBuffers[TextureId]
end

--[=[
	Returns the internal map of all cached texture buffers keyed by TextureId.
	@return { [number]: buffer } -- Map of TextureId to RGBA buffers.
]=]
function TextureTable.GetAllCachedBuffers(): { [number]: buffer }
	return TextureTable.CachedBuffers
end

--[=[
	Returns the monotonically incremented texture cache version counter.
	@return number -- Current cache version integer.
]=]
function TextureTable.GetVersion(): number
	return CacheVersion
end

return TextureTable