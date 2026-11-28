--!strict
--!native
--!optimize 2

--[=[
	@class SpriteGameObject
	Polymorphic GameObject subclass for DOOM-style billboard image entities.
	Always points to a registered texture entry in TextureTable.
]=]

-- Libraries --
local GameObject = require(script.Parent)
local TextureTable = require(
	game:GetService("ReplicatedStorage")
		:WaitForChild("Shared")
		:WaitForChild("Systems")
		:WaitForChild("Render")
		:WaitForChild("Texture")
		:WaitForChild("TextureTable")
)

export type BillboardMode = "Cylindrical" | "Spherical"

export type SpriteGameObjectProps = GameObject.GameObjectProps & {
	TextureId: number?,
	TextureUrl: string?,
	TextureName: string?,
	BillboardMode: BillboardMode?,
	FlipX: boolean?,
	AlphaCutoff: number?,
}

export type SpriteGameObject = GameObject.GameObject & {
	TextureId: number,
	BillboardMode: BillboardMode,
	FlipX: boolean,
	AlphaCutoff: number,
	SetTextureId: (self: SpriteGameObject, NewTextureId: number) -> (),
	SetTextureUrl: (self: SpriteGameObject, RawUrl: string, TextureName: string?) -> number,
	SetTextureName: (self: SpriteGameObject, TextureName: string) -> boolean,
	GetTextureUrl: (self: SpriteGameObject) -> string,
}

local SpriteGameObject = GameObject.Extend(GameObject, "SpriteGameObject")

local function ResolveInitialTextureId(Options: SpriteGameObjectProps): number
	if Options.TextureUrl and Options.TextureUrl ~= "" then
		local RegisteredId = TextureTable.RegisterUrl(Options.TextureUrl, Options.TextureName, true)
		if RegisteredId > 0 then
			return RegisteredId
		end
	end

	if Options.TextureId and Options.TextureId > 0 then
		return Options.TextureId
	end

	if Options.TextureName and Options.TextureName ~= "" then
		local TranslatedId = TextureTable.TranslateNameToId(Options.TextureName)
		if TranslatedId > 0 then
			return TranslatedId
		end
	end

	error("[SpriteGameObject] Must provide a valid TextureId, TextureUrl, or registered TextureName in TextureTable.")
end

--[=[
	Constructs a SpriteGameObject that always references a texture in TextureTable.
	@param Props SpriteGameObjectProps -- Transform properties plus TextureId, TextureUrl, or TextureName.
	@return SpriteGameObject
]=]
function SpriteGameObject.new(Props: SpriteGameObjectProps): SpriteGameObject
	local Base = GameObject.new(Props)
	local ResolvedTextureId = ResolveInitialTextureId(Props)

	local self: any = setmetatable(Base, SpriteGameObject)
	self.ClassName = SpriteGameObject.ClassName
	self.TextureId = ResolvedTextureId
	self.BillboardMode = Props.BillboardMode or "Cylindrical"
	self.FlipX = if Props.FlipX ~= nil then Props.FlipX else false
	self.AlphaCutoff = if Props.AlphaCutoff ~= nil then Props.AlphaCutoff else 128

	return self :: SpriteGameObject
end

function SpriteGameObject:GetTextureId(): number
	return self.TextureId
end

function SpriteGameObject:SetTextureId(NewTextureId: number)
	assert(type(NewTextureId) == "number" and NewTextureId > 0, "[SpriteGameObject] TextureId must be > 0.")
	self.TextureId = NewTextureId
end

function SpriteGameObject:SetTextureUrl(RawUrl: string, TextureName: string?): number
	local AssignedId = TextureTable.RegisterUrl(RawUrl, TextureName, true)
	assert(AssignedId > 0, "[SpriteGameObject] Failed to register TextureUrl in TextureTable.")
	self.TextureId = AssignedId
	return AssignedId
end

function SpriteGameObject:SetTextureName(TextureName: string): boolean
	local ResolvedId = TextureTable.TranslateNameToId(TextureName)
	if ResolvedId <= 0 then
		return false
	end
	self.TextureId = ResolvedId
	return true
end

function SpriteGameObject:GetTextureBuffer(): buffer?
	return TextureTable.GetTextureBuffer(self.TextureId)
end

function SpriteGameObject:GetTextureUrl(): string
	return TextureTable.IdToUrl[self.TextureId] or ""
end

function SpriteGameObject:IsRenderable(): boolean
	return self.Visible and self.TextureId > 0 and TextureTable.GetTextureBuffer(self.TextureId) ~= nil
end

return SpriteGameObject
