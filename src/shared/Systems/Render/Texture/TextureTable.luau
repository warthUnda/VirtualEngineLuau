--!strict
--!native
--!optimize 2

--[=[
	@class TextureTable
	Shared 8-bit texture registry (IDs 1..255) mapping asset URLs, names, and raw
	RGBA buffers to resampled 64x64 pixel buffers broadcast to parallel render workers.
]=]

const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

const RenderConfig =
	require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Configs"):WaitForChild("RenderConfig"))
const TextureTableHelper = require(script.Parent:WaitForChild("TextureTableHelper"))

const TEXTURE_SIZE = RenderConfig.TextureSize :: number
const MAX_TEXTURE_ID = RenderConfig.MaxTextureRegistryId :: number
const STUDS_TEXTURE_ID = MAX_TEXTURE_ID :: number

export type TextureEntry = {
	Id: number,
	Url: string,
	Name: string,
}

local NextDynamicId = 1 :: number
local CacheVersion = 0 :: number
local BufferToId = setmetatable({} :: { [buffer]: number }, { __mode = "k" })

local TextureTable = {
	ResampleTextureBuffer = TextureTableHelper.ResampleTextureBuffer,
	DecodeRawUrl = TextureTableHelper.DecodeRawUrl,
}
TextureTable.Entries = {} :: { [number]: TextureEntry }
TextureTable.IdToName = {} :: { [number]: string }
TextureTable.NameToId = {} :: { [string]: number }
TextureTable.IdToUrl = {} :: { [number]: string }
TextureTable.UrlToId = {} :: { [string]: number }
TextureTable.CachedBuffers = {} :: { [number]: buffer }

local function registerBuiltInTextures()
	const StudsBuf = TextureTableHelper.BuildStudsBuffer()
	TextureTable.CachedBuffers[STUDS_TEXTURE_ID] = StudsBuf
	BufferToId[StudsBuf] = STUDS_TEXTURE_ID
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

registerBuiltInTextures()

function TextureTable.NormalizeUrl(RawUrl: string): string
	return (string.match(RawUrl, "^%s*(.-)%s*$") or "") :: string
end

function TextureTable.ResetEntries()
	table.clear(TextureTable.Entries)
	table.clear(TextureTable.IdToName)
	table.clear(TextureTable.NameToId)
	table.clear(TextureTable.IdToUrl)
	table.clear(TextureTable.UrlToId)
	table.clear(TextureTable.CachedBuffers)
	table.clear(BufferToId)
	NextDynamicId = 1
	registerBuiltInTextures()
	CacheVersion += 1
end

local function allocateNextId(): number
	while NextDynamicId < STUDS_TEXTURE_ID and TextureTable.Entries[NextDynamicId] ~= nil do
		NextDynamicId += 1
	end
	if NextDynamicId >= STUDS_TEXTURE_ID then
		return 0
	end
	const Assigned = NextDynamicId :: number
	NextDynamicId += 1
	return Assigned
end

--[=[
	Registers an in-memory RGBA buffer under a dynamic TextureId so parallel
	worker Actors can sample procedural GameObject textures by ID.
	@param RawBuffer buffer
	@param TextureName string?
	@return number
]=]
function TextureTable.RegisterBuffer(RawBuffer: buffer, TextureName: string?): number
	if typeof(RawBuffer) ~= "buffer" then
		return 0
	end
	const Existing = BufferToId[RawBuffer]
	if Existing and TextureTable.CachedBuffers[Existing] ~= nil then
		return Existing
	end

	const AssignedId = allocateNextId()
	if AssignedId <= 0 then
		return 0
	end

	const ExpectedBytes = TEXTURE_SIZE * TEXTURE_SIZE * 4 :: number
	local CachedBuf = RawBuffer
	if buffer.len(RawBuffer) ~= ExpectedBytes then
		const Dim = math.max(1, math.floor(math.sqrt(buffer.len(RawBuffer) // 4))) :: number
		CachedBuf = TextureTableHelper.ResampleTextureBuffer(RawBuffer, Dim, Dim, TEXTURE_SIZE)
	end

	const ResolvedName = if TextureName and TextureName ~= "" then TextureName else ("Buffer_" .. tostring(AssignedId))
	const SyntheticUrl = "buffer://" .. tostring(AssignedId)
	TextureTable.IdToName[AssignedId] = ResolvedName
	if not TextureTable.NameToId[ResolvedName] then
		TextureTable.NameToId[ResolvedName] = AssignedId
	end
	TextureTable.IdToUrl[AssignedId] = SyntheticUrl
	TextureTable.CachedBuffers[AssignedId] = CachedBuf
	TextureTable.Entries[AssignedId] = { Id = AssignedId, Url = SyntheticUrl, Name = ResolvedName }
	BufferToId[RawBuffer] = AssignedId
	BufferToId[CachedBuf] = AssignedId
	CacheVersion += 1
	return AssignedId
end

function TextureTable.RegisterUrl(RawUrl: string, TextureName: string?, DecodeNow: boolean?): (number, boolean)
	const NormalizedUrl = TextureTable.NormalizeUrl(RawUrl)
	if NormalizedUrl == "" then
		return 0, false
	end

	const ExistingId = TextureTable.UrlToId[NormalizedUrl]
	if ExistingId then
		return ExistingId, false
	end

	const AssignedId = allocateNextId()
	if AssignedId <= 0 then
		return 0, false
	end

	const ResolvedName = if TextureName and TextureName ~= "" then TextureName else ("Decal_" .. tostring(AssignedId))
	TextureTable.IdToName[AssignedId] = ResolvedName
	if not TextureTable.NameToId[ResolvedName] then
		TextureTable.NameToId[ResolvedName] = AssignedId
	end
	TextureTable.IdToUrl[AssignedId] = NormalizedUrl
	TextureTable.UrlToId[NormalizedUrl] = AssignedId
	TextureTable.Entries[AssignedId] = { Id = AssignedId, Url = NormalizedUrl, Name = ResolvedName }

	if DecodeNow ~= false then
		const DecodedBuffer = TextureTableHelper.DecodeRawUrl(NormalizedUrl)
		if DecodedBuffer then
			TextureTable.CachedBuffers[AssignedId] = DecodedBuffer
			BufferToId[DecodedBuffer] = AssignedId
			CacheVersion += 1
		end
	end

	return AssignedId, true
end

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
		const SharedName = if TextureName and TextureName ~= ""
			then TextureName
			else (TextureTable.IdToName[TextureId] or ("Decal_" .. tostring(TextureId)))
		if TextureName and TextureName ~= "" then
			TextureTable.IdToName[TextureId] = TextureName
			if not TextureTable.NameToId[TextureName] then
				TextureTable.NameToId[TextureName] = TextureId
			end
		end
		TextureTable.Entries[TextureId] = { Id = TextureId, Url = NormalizedUrl, Name = SharedName }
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
	if TextureId >= NextDynamicId and TextureId < STUDS_TEXTURE_ID then
		NextDynamicId = TextureId + 1
	end

	const DecodedBuffer = TextureTableHelper.DecodeRawUrl(NormalizedUrl)
	if DecodedBuffer then
		TextureTable.CachedBuffers[TextureId] = DecodedBuffer
		BufferToId[DecodedBuffer] = TextureId
		CacheVersion += 1
		return DecodedBuffer, true
	end
	return nil, false
end

function TextureTable.ExportEntries(): { TextureEntry }
	const Exported = {} :: { TextureEntry }
	for _, Entry: TextureEntry in pairs(TextureTable.Entries) do
		if Entry.Id ~= STUDS_TEXTURE_ID and string.sub(Entry.Url, 1, 9) ~= "buffer://" then
			table.insert(Exported, Entry)
		end
	end
	table.sort(Exported, function(A: TextureEntry, B: TextureEntry): boolean
		return A.Id < B.Id
	end)
	return Exported
end

function TextureTable.GetRegisteredIds(): { number }
	const Ids = {} :: { number }
	for TextureId in pairs(TextureTable.IdToName) do
		table.insert(Ids, TextureId)
	end
	table.sort(Ids)
	return Ids
end

function TextureTable.TranslateIdToName(TextureId: number): string
	return TextureTable.IdToName[TextureId] or ""
end

function TextureTable.TranslateNameToId(TextureName: string): number
	return TextureTable.NameToId[TextureName] or 0
end

function TextureTable.GetTextureBuffer(TextureId: number): buffer?
	return TextureTable.CachedBuffers[TextureId]
end

function TextureTable.GetAllCachedBuffers(): { [number]: buffer }
	return TextureTable.CachedBuffers
end

function TextureTable.GetVersion(): number
	return CacheVersion
end

return TextureTable
