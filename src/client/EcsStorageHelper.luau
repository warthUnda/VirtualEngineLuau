--!strict
--!native
--!optimize 2

-- Services --
const CollectionService = game:GetService("CollectionService") :: CollectionService
const Players = game:GetService("Players") :: Players
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Libraries --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const EcsConfigs = require(SharedFolder:WaitForChild("Configs"):WaitForChild("EcsConfigs"))
const VerticeFile = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Render"):WaitForChild("Core"):WaitForChild("VerticeFile"))
const TextureTable = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Render"):WaitForChild("Texture"):WaitForChild("TextureTable"))

-- Configs --
const PLANE_TAG = EcsConfigs.PlaneCollectionTag :: string
const SHAPE_CUBE = VerticeFile.ShapeToId.Cube :: number
const SHAPE_SPHERE = VerticeFile.ShapeToId.Sphere :: number
const SHAPE_CYLINDER = VerticeFile.ShapeToId.Cylinder :: number
const SHAPE_WEDGE = VerticeFile.ShapeToId.Triangle :: number
const SHAPE_PLANE = VerticeFile.ShapeToId.Plane :: number

-- Tables --
local EcsStorageHelper = {}

-- Functions --

--[=[
	Returns true when `TargetInstance` belongs to a Roblox `Player.Character` rig.

	@param TargetInstance Instance -- Candidate workspace descendant.
	@return boolean -- True when part of a player character.
]=]
function EcsStorageHelper.IsCharacterDescendant(TargetInstance: Instance): boolean
	for _, PlayerObj: Player in ipairs(Players:GetPlayers()) do
		const Character = PlayerObj.Character
		if Character and (TargetInstance == Character or TargetInstance:IsDescendantOf(Character)) then
			return true
		end
	end
	const AncestorModel = TargetInstance:FindFirstAncestorWhichIsA("Model")
	if AncestorModel and Players:GetPlayerFromCharacter(AncestorModel) then
		return true
	end
	return false
end

--[=[
	Resolves `(ShapeId, Size, Right, Up, Look)` for a `BasePart` using `[Right, Up, Look]` basis conventions.

	@param Part BasePart -- Source workspace part.
	@return (number, Vector3, Vector3, Vector3, Vector3) -- Shape layout tuple.
]=]
function EcsStorageHelper.GetShapeLayout(Part: BasePart): (number, Vector3, Vector3, Vector3, Vector3)
	const CFrameValue = Part.CFrame
	const Size = Part.Size
	const Right = CFrameValue.RightVector
	const Up = CFrameValue.UpVector
	const Look = CFrameValue.LookVector

	const ShapeIdAttr = Part:GetAttribute("ShapeId")
	if typeof(ShapeIdAttr) == "number" and VerticeFile.IdToShape[ShapeIdAttr] ~= nil then
		return ShapeIdAttr, Size, Right, Up, Look
	end

	const ShapeNameAttr = Part:GetAttribute("Shape")
	if typeof(ShapeNameAttr) == "string" and VerticeFile.ShapeToId[ShapeNameAttr] ~= nil then
		return VerticeFile.ShapeToId[ShapeNameAttr], Size, Right, Up, Look
	end

	if CollectionService:HasTag(Part, PLANE_TAG) then
		return SHAPE_PLANE, Size, Right, Up, Look
	end

	local IsWedge = Part:IsA("WedgePart") or Part:IsA("CornerWedgePart") :: boolean
	local PartShape: Enum.PartType? = nil
	if Part:IsA("Part") then
		PartShape = Part.Shape
		if PartShape == Enum.PartType.Wedge or PartShape == Enum.PartType.CornerWedge then
			IsWedge = true
		end
	end

	if IsWedge then
		return SHAPE_WEDGE, Size, -Right, Up, -Look
	end
	if PartShape == Enum.PartType.Ball then
		return SHAPE_SPHERE, Size, Right, Up, Look
	end
	if PartShape == Enum.PartType.Cylinder then
		return SHAPE_CYLINDER, Vector3.new(Size.Y, Size.X, Size.Z), Up, Right, -Look
	end

	return SHAPE_CUBE, Size, Right, Up, Look
end

--[=[
	Resolves `TextureId` (`0..255`) from `TextureId` / `TextureName` / `TextureUrl` attributes or a child `Decal`.

	@param Part BasePart -- Source workspace part.
	@return number -- Registered texture ID (`0` when untextured).
]=]
function EcsStorageHelper.ResolvePartTextureId(Part: BasePart): number
	const TextureIdAttr = Part:GetAttribute("TextureId")
	if typeof(TextureIdAttr) == "number" and TextureIdAttr == TextureIdAttr and TextureIdAttr > 0 then
		return math.clamp(math.floor(TextureIdAttr), 0, 255)
	end

	const TextureNameAttr = Part:GetAttribute("TextureName")
	if typeof(TextureNameAttr) == "string" and TextureNameAttr ~= "" then
		const TranslatedId = TextureTable.TranslateNameToId(TextureNameAttr)
		if TranslatedId > 0 then
			return TranslatedId
		end
	end

	const TextureUrlAttr = Part:GetAttribute("TextureUrl")
	if typeof(TextureUrlAttr) == "string" and TextureUrlAttr ~= "" then
		const RegisteredId: number = TextureTable.RegisterUrl(TextureUrlAttr, Part.Name, true)
		if RegisteredId > 0 then
			return RegisteredId
		end
	end

	const PartDecal = Part:FindFirstChildWhichIsA("Decal", true) :: Decal?
	if PartDecal and PartDecal.Texture ~= "" then
		const DecalId: number = TextureTable.RegisterUrl(PartDecal.Texture, PartDecal.Name, true)
		if DecalId > 0 then
			return DecalId
		end
	end

	return 0
end

return EcsStorageHelper
