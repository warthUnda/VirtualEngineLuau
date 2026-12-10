--!strict
--!native
--!optimize 2

--[=[
	@class EngineAttributes
	Exact attribute, tag, and diagnostic codec matching VirtualEngine's
	`EcsBitfieldHelper`, `EcsStorageHelper`, and `ShadowsMath` contracts.
]=]

-- Services --
const CollectionService = game:GetService("CollectionService") :: CollectionService

-- Configs --
const ALL_FACES_MASK = 0x3F :: number
const PLANE_TAG = "Plane" :: string
const MIN_CASTER_HEIGHT = 1.2 :: number
const MAX_CASTER_FOOTPRINT = 150 :: number
const LARGE_CHUNK_THRESHOLD = 48 :: number
const THIN_OCCLUDER_THRESHOLD = 1.5 :: number
const AXIS_EPSILON = 1e-3 :: number

export type FaceDescriptor = {
	Key: string,
	Label: string,
	ShortLabel: string,
	AxisLabel: string,
	Bit: number,
	NormalId: Enum.NormalId,
	AttrName: string,
}

export type PartDiagnostics = {
	FaceMask: number,
	VisibleFaceCount: number,
	HiddenFaceCount: number,
	CastShadow: boolean,
	ShadowAutoSkipped: boolean,
	ShadowSkipReason: string?,
	IsAxisAligned: boolean,
	IsAnchored: boolean,
	ShapeLabel: string,
	HasTexture: boolean,
	IsThinWall: boolean,
	IsOversizedChunk: boolean,
}

export type SelectionSummary = {
	Count: number,
	FaceStates: { [number]: number }, -- 0 = all hidden, 1 = all visible, 2 = mixed
	ShadowState: number, -- 0 = all off, 1 = all on, 2 = mixed
	AnchoredState: number, -- 0 = all unanchored, 1 = all anchored, 2 = mixed
	ShapeMode: string, -- "Auto", "Cube", "Plane", "Triangle", "Sphere", "Cylinder", or "Mixed"
	AxisAlignedCount: number,
	RotatedCount: number,
	TexturedCount: number,
	HiddenFaceTotal: number,
	PossibleFaceTotal: number,
	ShadowAutoSkipCount: number,
	ThinWallCount: number,
	OversizedCount: number,
}

-- Tables --
const FACES: { FaceDescriptor } = {
	{ Key = "Front", Label = "Front (-Z)", ShortLabel = "FRONT", AxisLabel = "-Z", Bit = 0x01, NormalId = Enum.NormalId.Front, AttrName = "FaceFront" },
	{ Key = "Back", Label = "Back (+Z)", ShortLabel = "BACK", AxisLabel = "+Z", Bit = 0x02, NormalId = Enum.NormalId.Back, AttrName = "FaceBack" },
	{ Key = "Top", Label = "Top (+Y)", ShortLabel = "TOP", AxisLabel = "+Y", Bit = 0x04, NormalId = Enum.NormalId.Top, AttrName = "FaceTop" },
	{ Key = "Bottom", Label = "Bottom (-Y)", ShortLabel = "BOTTOM", AxisLabel = "-Y", Bit = 0x08, NormalId = Enum.NormalId.Bottom, AttrName = "FaceBottom" },
	{ Key = "Right", Label = "Right (+X)", ShortLabel = "RIGHT", AxisLabel = "+X", Bit = 0x10, NormalId = Enum.NormalId.Right, AttrName = "FaceRight" },
	{ Key = "Left", Label = "Left (-X)", ShortLabel = "LEFT", AxisLabel = "-X", Bit = 0x20, NormalId = Enum.NormalId.Left, AttrName = "FaceLeft" },
}

const FACE_TOKEN_TO_MASK: { [string]: number } = {
	front = 0x01, ["+z"] = 0x01,
	back = 0x02, ["-z"] = 0x02,
	top = 0x04, upper = 0x04, ["+y"] = 0x04,
	bottom = 0x08, lower = 0x08, ["-y"] = 0x08,
	right = 0x10, ["+x"] = 0x10,
	left = 0x20, ["-x"] = 0x20,
	all = 0x3F, none = 0x00,
}

const VALID_SHAPES: { [string]: boolean } = {
	Cube = true,
	Sphere = true,
	Cylinder = true,
	Triangle = true,
	Plane = true,
}

const SHAPE_ID_TO_NAME: { [number]: string } = {
	[0] = "Cube",
	[1] = "Sphere",
	[2] = "Cylinder",
	[3] = "Triangle",
	[4] = "Plane",
}

const EngineAttributes = {
	AllFacesMask = ALL_FACES_MASK,
	PlaneTag = PLANE_TAG,
	Faces = FACES,
	ShapeOptions = { "Auto", "Cube", "Plane", "Triangle", "Sphere", "Cylinder" } :: { string },
}

-- Local Functions --
local function CountBits6(Mask: number): number
	local Count = 0 :: number
	for _, Face in ipairs(FACES) do
		if bit32.btest(Mask, Face.Bit) then
			Count += 1
		end
	end
	return Count
end

-- Functions --
-- ============================================================================
-- 1. FACE MASK CODEC (MATCHES EcsBitfieldHelper.ResolvePartFaceMask)
-- ============================================================================

--[=[
	Reads the effective 6-bit face visibility mask (`0..63`) for `Part`.
	@param Part BasePart -- Target workspace part.
	@return number -- 6-bit mask (`0x3F` = all 6 faces visible).
]=]
function EngineAttributes.ReadFaceMask(Part: BasePart): number
	const RawMask = Part:GetAttribute("FaceMask")
	if typeof(RawMask) == "number" then
		if RawMask ~= RawMask then
			return 0
		end
		return math.clamp(math.floor(RawMask), 0, ALL_FACES_MASK)
	end

	const VisibleAttr = Part:GetAttribute("VisibleFaces")
	if typeof(VisibleAttr) == "string" then
		local Mask = 0 :: number
		for Token: string in string.gmatch(string.lower(VisibleAttr), "[%a%+%-]+") do
			const Bit = FACE_TOKEN_TO_MASK[Token]
			if Bit ~= nil then
				Mask = bit32.bor(Mask, Bit)
			end
		end
		return Mask
	end

	local Mask = ALL_FACES_MASK :: number
	for _, Face in ipairs(FACES) do
		if Part:GetAttribute(Face.AttrName) == false then
			Mask = bit32.band(Mask, bit32.bnot(Face.Bit))
		end
	end
	return Mask
end

--[=[
	Formats a 6-bit face visibility mask into a canonical `VisibleFaces` string.
	@param Mask number -- 6-bit mask (`0..63`).
	@return string -- Comma-separated face names or `"None"`.
]=]
function EngineAttributes.FormatVisibleFaces(Mask: number): string
	const Clamped = bit32.band(math.floor(Mask), ALL_FACES_MASK) :: number
	if Clamped == 0 then
		return "None"
	end
	if Clamped == ALL_FACES_MASK then
		return "All"
	end
	const Parts = {} :: { string }
	for _, Face in ipairs(FACES) do
		if bit32.btest(Clamped, Face.Bit) then
			table.insert(Parts, Face.Key)
		end
	end
	return table.concat(Parts, ", ")
end

--[=[
	Writes a clean, conflict-free 6-bit face visibility mask onto `Part`.
	Clears stale `FaceMask` / `Face*` attributes and removes `VisibleFaces` when all 6 faces are visible.
	@param Part BasePart -- Target workspace part.
	@param Mask number -- Desired 6-bit mask (`0..63`).
]=]
function EngineAttributes.WriteFaceMask(Part: BasePart, Mask: number)
	const Clamped = bit32.band(math.floor(Mask), ALL_FACES_MASK) :: number
	Part:SetAttribute("FaceMask", nil)
	for _, Face in ipairs(FACES) do
		Part:SetAttribute(Face.AttrName, nil)
	end
	if Clamped == ALL_FACES_MASK then
		Part:SetAttribute("VisibleFaces", nil)
		return
	end
	Part:SetAttribute("VisibleFaces", EngineAttributes.FormatVisibleFaces(Clamped))
end

-- ============================================================================
-- 2. SHADOW, SHAPE, TEXTURE & AXIS DIAGNOSTICS
-- ============================================================================

--[=[
	Resolves whether planar shadows are enabled for `Part`.
	@param Part BasePart -- Target workspace part.
	@return boolean -- True when shadow casting is enabled.
]=]
function EngineAttributes.ReadCastShadow(Part: BasePart): boolean
	const ShadowToggle = Part:GetAttribute("ShadowToggle")
	if typeof(ShadowToggle) == "boolean" then
		return ShadowToggle
	end
	const CastShadowAttr = Part:GetAttribute("CastShadow")
	if typeof(CastShadowAttr) == "boolean" then
		return CastShadowAttr
	end
	return Part.CastShadow
end

--[=[
	Writes `ShadowToggle` and synchronizes `Part.CastShadow`, clearing redundant `CastShadow` attribute.
	@param Part BasePart -- Target workspace part.
	@param Enabled boolean -- Desired shadow casting state.
]=]
function EngineAttributes.WriteCastShadow(Part: BasePart, Enabled: boolean)
	Part:SetAttribute("CastShadow", nil)
	Part:SetAttribute("ShadowToggle", Enabled)
	Part.CastShadow = Enabled
end

--[=[
	Reads the explicit engine shape override (`"Auto"` when using Roblox part shape).
	@param Part BasePart -- Target workspace part.
	@return string -- `"Auto"`, `"Cube"`, `"Plane"`, `"Triangle"`, `"Sphere"`, or `"Cylinder"`.
]=]
function EngineAttributes.ReadShapeOverride(Part: BasePart): string
	const ShapeIdAttr = Part:GetAttribute("ShapeId")
	if typeof(ShapeIdAttr) == "number" and SHAPE_ID_TO_NAME[ShapeIdAttr] ~= nil then
		return SHAPE_ID_TO_NAME[ShapeIdAttr]
	end
	const ShapeNameAttr = Part:GetAttribute("Shape")
	if typeof(ShapeNameAttr) == "string" and VALID_SHAPES[ShapeNameAttr] then
		return ShapeNameAttr
	end
	if CollectionService:HasTag(Part, PLANE_TAG) then
		return "Plane"
	end
	return "Auto"
end

--[=[
	Applies an explicit VirtualEngine shape override or resets to `"Auto"`.
	@param Part BasePart -- Target workspace part.
	@param ShapeMode string -- `"Auto"`, `"Cube"`, `"Plane"`, `"Triangle"`, `"Sphere"`, or `"Cylinder"`.
]=]
function EngineAttributes.WriteShapeOverride(Part: BasePart, ShapeMode: string)
	Part:SetAttribute("ShapeId", nil)
	if ShapeMode == "Auto" then
		Part:SetAttribute("Shape", nil)
		if CollectionService:HasTag(Part, PLANE_TAG) then
			CollectionService:RemoveTag(Part, PLANE_TAG)
		end
		return
	end
	if ShapeMode == "Plane" then
		Part:SetAttribute("Shape", "Plane")
		if not CollectionService:HasTag(Part, PLANE_TAG) then
			CollectionService:AddTag(Part, PLANE_TAG)
		end
		return
	end
	if CollectionService:HasTag(Part, PLANE_TAG) then
		CollectionService:RemoveTag(Part, PLANE_TAG)
	end
	Part:SetAttribute("Shape", ShapeMode)
end

--[=[
	Returns whether `Part` satisfies VirtualEngine's identity-basis AABB fast path (`Orientation == 0,0,0`).
	@param Part BasePart -- Target workspace part.
	@return boolean -- True when axis-aligned.
]=]
function EngineAttributes.IsAxisAligned(Part: BasePart): boolean
	const Ori = Part.Orientation
	return math.abs(Ori.X) <= AXIS_EPSILON and math.abs(Ori.Y) <= AXIS_EPSILON and math.abs(Ori.Z) <= AXIS_EPSILON
end

--[=[
	Returns whether `Part` resolves to a textured material in `EcsStorageHelper.ResolvePartTextureId`.
	@param Part BasePart -- Target workspace part.
	@return boolean -- True when textured.
]=]
function EngineAttributes.HasTexture(Part: BasePart): boolean
	const TexId = Part:GetAttribute("TextureId")
	if typeof(TexId) == "number" and TexId == TexId and TexId > 0 then
		return true
	end
	const TexName = Part:GetAttribute("TextureName")
	if typeof(TexName) == "string" and TexName ~= "" then
		return true
	end
	const TexUrl = Part:GetAttribute("TextureUrl")
	if typeof(TexUrl) == "string" and TexUrl ~= "" then
		return true
	end
	const ChildDecal = Part:FindFirstChildWhichIsA("Decal", true) :: Decal?
	return ChildDecal ~= nil and ChildDecal.Texture ~= ""
end

--[=[
	Computes full VirtualEngine optimization diagnostics for a single `BasePart`.
	@param Part BasePart -- Target workspace part.
	@return PartDiagnostics -- Computed diagnostics record.
]=]
function EngineAttributes.InspectPart(Part: BasePart): PartDiagnostics
	const Mask = EngineAttributes.ReadFaceMask(Part) :: number
	const VisibleCount = CountBits6(Mask) :: number
	const Size = Part.Size
	const CastShadow = EngineAttributes.ReadCastShadow(Part) :: boolean
	local SkipReason: string? = nil
	if Size.Y < MIN_CASTER_HEIGHT then
		SkipReason = "Height < 1.2 studs"
	elseif math.max(Size.X, Size.Z) > MAX_CASTER_FOOTPRINT then
		SkipReason = "Footprint > 150 studs"
	end
	const MinAxis = math.min(Size.X, Size.Y, Size.Z) :: number
	const MaxAxis = math.max(Size.X, Size.Y, Size.Z) :: number
	return {
		FaceMask = Mask,
		VisibleFaceCount = VisibleCount,
		HiddenFaceCount = 6 - VisibleCount,
		CastShadow = CastShadow,
		ShadowAutoSkipped = SkipReason ~= nil,
		ShadowSkipReason = SkipReason,
		IsAxisAligned = EngineAttributes.IsAxisAligned(Part),
		IsAnchored = Part.Anchored,
		ShapeLabel = EngineAttributes.ReadShapeOverride(Part),
		HasTexture = EngineAttributes.HasTexture(Part),
		IsThinWall = MinAxis < THIN_OCCLUDER_THRESHOLD and MaxAxis >= 12,
		IsOversizedChunk = MaxAxis > LARGE_CHUNK_THRESHOLD,
	}
end

--[=[
	Aggregates diagnostics and tri-state controls across a list of selected `BasePart`s.
	@param Parts { BasePart } -- Active selection list.
	@return SelectionSummary -- Aggregated summary for UI rendering.
]=]
function EngineAttributes.SummarizeSelection(Parts: { BasePart }): SelectionSummary
	const Count = #Parts :: number
	const FaceStates: { [number]: number } = {}
	local ShadowOn, AnchoredOn = 0, 0
	local AxisCount, RotatedCount, TexCount = 0, 0, 0
	local HiddenTotal, AutoSkipCount, ThinCount, OversizedCount = 0, 0, 0, 0
	local SharedShape: string? = nil
	local ShapeMixed = false

	const FaceVisibleCounts: { [number]: number } = {}
	for _, Face in ipairs(FACES) do
		FaceVisibleCounts[Face.Bit] = 0
	end

	for _, Part in ipairs(Parts) do
		const Info = EngineAttributes.InspectPart(Part)
		for _, Face in ipairs(FACES) do
			if bit32.btest(Info.FaceMask, Face.Bit) then
				FaceVisibleCounts[Face.Bit] += 1
			end
		end
		if Info.CastShadow then ShadowOn += 1 end
		if Info.IsAnchored then AnchoredOn += 1 end
		if Info.IsAxisAligned then AxisCount += 1 else RotatedCount += 1 end
		if Info.HasTexture then TexCount += 1 end
		if Info.ShadowAutoSkipped then AutoSkipCount += 1 end
		if Info.IsThinWall then ThinCount += 1 end
		if Info.IsOversizedChunk then OversizedCount += 1 end
		HiddenTotal += Info.HiddenFaceCount

		if SharedShape == nil then
			SharedShape = Info.ShapeLabel
		elseif SharedShape ~= Info.ShapeLabel then
			ShapeMixed = true
		end
	end

	for _, Face in ipairs(FACES) do
		const Vis = FaceVisibleCounts[Face.Bit]
		FaceStates[Face.Bit] = if Vis == 0 then 0 elseif Vis == Count then 1 else 2
	end

	return {
		Count = Count,
		FaceStates = FaceStates,
		ShadowState = if ShadowOn == 0 then 0 elseif ShadowOn == Count then 1 else 2,
		AnchoredState = if AnchoredOn == 0 then 0 elseif AnchoredOn == Count then 1 else 2,
		ShapeMode = if Count == 0 then "Auto" elseif ShapeMixed then "Mixed" else (SharedShape or "Auto"),
		AxisAlignedCount = AxisCount,
		RotatedCount = RotatedCount,
		TexturedCount = TexCount,
		HiddenFaceTotal = HiddenTotal,
		PossibleFaceTotal = Count * 6,
		ShadowAutoSkipCount = AutoSkipCount,
		ThinWallCount = ThinCount,
		OversizedCount = OversizedCount,
	}
end

return EngineAttributes
