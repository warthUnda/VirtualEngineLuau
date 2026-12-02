--!strict
--!native
--!optimize 2

--[=[
	@class ServerEcsStorage
	Server-authoritative ECS storage populated from `Workspace` `BasePart`s
	(reusing `VirtualEngine`'s shape and texture conventions) when
	`EcsConfigs.ReplicationEnabled` is enabled.
]=]

const CollectionService = game:GetService("CollectionService") :: CollectionService
const Players = game:GetService("Players") :: Players
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const EcsConfigs = require(SharedFolder:WaitForChild("Configs"):WaitForChild("EcsConfigs"))
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const SettingsComponent = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Ecs"))
const EcsBitfieldHelper = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Ecs"):WaitForChild("EcsBitfieldHelper"))
const ComponentLibrary = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Ecs"):WaitForChild("ComponentLibrary"))
const VerticeFile = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Render"):WaitForChild("Geometry"):WaitForChild("Vertice"):WaitForChild("VerticeFile"))
const TextureTable = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Render"):WaitForChild("Texture"):WaitForChild("TextureTable"))
const OopLinker = require(SharedFolder:WaitForChild("SubSystems"):WaitForChild("OopLinker"))

const MAX_ENTITIES = EcsConfigs.MaxEntities :: number
const PLANE_TAG = EcsConfigs.PlaneCollectionTag :: string

const Storage = SettingsComponent.CreateStorage(MAX_ENTITIES)
const Linker = OopLinker.new(Storage)
const StaticFlags = buffer.create(MAX_ENTITIES)
const PartToId = {} :: { [BasePart]: number }
const MovingParts = {} :: { { Part: BasePart, Id: number } }

local ServerEcsStorage = {
	Storage = Storage,
	OopLinker = Linker,
	StaticFlags = StaticFlags,
}

local function isCharacterDescendant(Inst: Instance): boolean
	for _, Plr: Player in ipairs(Players:GetPlayers()) do
		const Char = Plr.Character
		if Char and (Inst == Char or Inst:IsDescendantOf(Char)) then
			return true
		end
	end
	const ModelAncestor = Inst:FindFirstAncestorWhichIsA("Model")
	return ModelAncestor ~= nil and Players:GetPlayerFromCharacter(ModelAncestor) ~= nil
end

local function getPartLayout(Part: BasePart): (number, Vector3, Vector3, Vector3, Vector3)
	const CF = Part.CFrame
	const Right, Up, Look = CF.RightVector, CF.UpVector, CF.LookVector
	const Size = Part.Size

	if CollectionService:HasTag(Part, PLANE_TAG) then
		return VerticeFile.ShapeToId.Plane, Size, Right, Up, Look
	end
	if Part:IsA("WedgePart") or Part:IsA("CornerWedgePart") then
		return VerticeFile.ShapeToId.Triangle, Size, -Right, Up, -Look
	end
	if Part:IsA("Part") then
		if Part.Shape == Enum.PartType.Ball then
			return VerticeFile.ShapeToId.Sphere, Size, Right, Up, Look
		elseif Part.Shape == Enum.PartType.Cylinder then
			return VerticeFile.ShapeToId.Cylinder, Vector3.new(Size.Y, Size.X, Size.Z), Up, Right, -Look
		elseif Part.Shape == Enum.PartType.Wedge or Part.Shape == Enum.PartType.CornerWedge then
			return VerticeFile.ShapeToId.Triangle, Size, -Right, Up, -Look
		end
	end
	return VerticeFile.ShapeToId.Cube, Size, Right, Up, Look
end

local function resolveTextureId(Part: BasePart): number
	const AttrTex = Part:GetAttribute("Texture")
	if type(AttrTex) == "string" and AttrTex ~= "" then
		return TextureTable.TranslateNameToId(AttrTex)
	end
	const DecalChild = Part:FindFirstChildWhichIsA("Decal")
	if DecalChild and DecalChild.Texture ~= "" then
		const Id = TextureTable.RegisterUrl(DecalChild.Texture, DecalChild.Name, false)
		return Id
	end
	if Part:IsA("Part") and Part.TopSurface == Enum.SurfaceType.Studs then
		return TextureTable.TranslateNameToId("studs")
	end
	return 0
end

function ServerEcsStorage.RegisterPart(Inst: Instance): number
	if Inst:IsA("Terrain") or not Inst:IsA("BasePart") then
		return 0
	end
	if PartToId[Inst] ~= nil or Inst.Transparency >= 1 or isCharacterDescendant(Inst) then
		return 0
	end

	const Id = SettingsComponent.AllocateEntity(Storage) :: number
	if Id <= 0 then
		return 0
	end
	PartToId[Inst] = Id
	buffer.writeu8(StaticFlags, Id - 1, if Inst.Anchored then 1 else 0)

	const Color = Inst.Color
	const R, G, B = math.round(Color.R * 255), math.round(Color.G * 255), math.round(Color.B * 255)
	const Alpha = math.round((1 - math.clamp(Inst.Transparency, 0, 1)) * 255)
	const ShapeId, ShapeSize, ShapeRight, ShapeUp, ShapeLook = getPartLayout(Inst)
	const TextureId = resolveTextureId(Inst)

	ComponentLibrary.AddSettingsComponent(Id, Storage)
	ComponentLibrary.SetShapeId(ShapeId, Id, Storage)
	ComponentLibrary.SetTextureId(TextureId, Id, Storage)
	ComponentLibrary.SetFaceMask(EcsBitfieldHelper.ResolvePartFaceMask(Inst), Id, Storage)
	ComponentLibrary.SetCastShadow(EcsBitfieldHelper.ResolvePartCastShadow(Inst), Id, Storage)
	ComponentLibrary.AddPositionComponent(Inst.Position, Id, Storage)
	ComponentLibrary.AddOrientationComponent(Inst.Orientation, Id, Storage)
	ComponentLibrary.AddDirectionComponent(ShapeRight, ShapeUp, ShapeLook, Id, Storage)
	ComponentLibrary.AddSizeComponent(ShapeSize, Id, Storage)
	ComponentLibrary.AddVisualComponent(R, G, B, Id, Storage, Alpha)
	SettingsComponent.MarkDirty(Id, Storage)

	if not Inst.Anchored then
		table.insert(MovingParts, { Part = Inst, Id = Id })
	end
	return Id
end

function ServerEcsStorage.PopulateFromWorkspace(): number
	for _, Descendant: Instance in ipairs(workspace:GetDescendants()) do
		ServerEcsStorage.RegisterPart(Descendant)
	end
	return Storage.EntityCount or 0
end

function ServerEcsStorage.StepMovingParts()
	for Index = #MovingParts, 1, -1 do
		const Entry = MovingParts[Index]
		const Part = Entry.Part
		if PartToId[Part] ~= Entry.Id then
			table.remove(MovingParts, Index)
		elseif Part.Parent == nil then
			PartToId[Part] = nil
			buffer.writeu8(StaticFlags, Entry.Id - 1, 0)
			SettingsComponent.FreeEntity(Entry.Id, Storage)
			table.remove(MovingParts, Index)
		else
			const _, _, ShapeRight, ShapeUp, ShapeLook = getPartLayout(Part)
			ComponentLibrary.AddPositionComponent(Part.Position, Entry.Id, Storage)
			ComponentLibrary.AddOrientationComponent(Part.Orientation, Entry.Id, Storage)
			ComponentLibrary.AddDirectionComponent(ShapeRight, ShapeUp, ShapeLook, Entry.Id, Storage)
			SettingsComponent.MarkDirty(Entry.Id, Storage)
		end
	end
end

function ServerEcsStorage.GetStorage(): EcsTypes.EcsStorageTable
	return Storage
end

function ServerEcsStorage.GetEntityCount(): number
	return (Storage.EntityCount or 0) :: number
end

return ServerEcsStorage
