--!strict
--!native
--!optimize 2

--[=[
	@class EcsStorageHelper
	Client ECS part-layout classification, `Vector3` transform buffer packing,
	two-tier hot/sleep moving-part tracking, and texture resolution helpers.
]=]

-- Services --
const CollectionService = game:GetService("CollectionService") :: CollectionService
const Players = game:GetService("Players") :: Players
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const RenderFolder = SharedFolder:WaitForChild("Systems"):WaitForChild("Render")

-- Libraries --
const EcsConfigs = require(SharedFolder:WaitForChild("Configs"):WaitForChild("EcsConfigs"))
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const SettingsComponent = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Ecs"))
const VerticeFile = require(RenderFolder:WaitForChild("Geometry"):WaitForChild("Vertice"):WaitForChild("VerticeFile"))
const TextureTable = require(RenderFolder:WaitForChild("Texture"):WaitForChild("TextureTable"))

-- Configs --
const MAX_ENTITIES = EcsConfigs.MaxEntities :: number
const PLANE_TAG = EcsConfigs.PlaneCollectionTag :: string
const POSITION_STRIDE, DIRECTION_STRIDE = EcsConfigs.PositionStride :: number, EcsConfigs.DirectionStride :: number
const SHAPE_CUBE, SHAPE_SPHERE = VerticeFile.ShapeToId.Cube :: number, VerticeFile.ShapeToId.Sphere :: number
const SHAPE_CYLINDER, SHAPE_WEDGE = VerticeFile.ShapeToId.Cylinder :: number, VerticeFile.ShapeToId.Triangle :: number
const SHAPE_PLANE = VerticeFile.ShapeToId.Plane :: number
const BASIS_NORMAL, BASIS_WEDGE, BASIS_CYLINDER = 0 :: number, 1 :: number, 2 :: number
const HOT_SLEEP_THRESHOLD, SLEEP_POLL_BUDGET = 8 :: number, 80 :: number
const DEG_TO_RAD = (math.pi / 180) :: number

-- Variables --
local HotCount, SleepCount, SleepCursor, SleepTick = 0 :: number, 0 :: number, 1 :: number, 0 :: number

-- Tables --
const MovingTierById = table.create(MAX_ENTITIES, 0) :: { number }
const MovingSlotById = table.create(MAX_ENTITIES, 0) :: { number }
const HotParts, HotIds, HotBasis = {} :: { BasePart }, {} :: { number }, {} :: { number }
const HotLastPos, HotLastOri, HotIdleFrames = {} :: { Vector3 }, {} :: { Vector3 }, {} :: { number }
const SleepParts, SleepIds, SleepBasis = {} :: { BasePart }, {} :: { number }, {} :: { number }
const SleepLastPos, SleepLastOri = {} :: { Vector3 }, {} :: { Vector3 }

local EcsStorageHelper = {}

-- Local Functions --
local function PushHot(Part: BasePart, Id: number, Basis: number, Pos: Vector3, Ori: Vector3)
	const Next = HotCount + 1 :: number
	HotCount = Next
	HotParts[Next], HotIds[Next], HotBasis[Next] = Part, Id, Basis
	HotLastPos[Next], HotLastOri[Next], HotIdleFrames[Next] = Pos, Ori, 0
	MovingTierById[Id], MovingSlotById[Id] = 1, Next
end

local function RemoveHotAt(Slot: number)
	const RemovedId, Last = HotIds[Slot] :: number, HotCount :: number
	if Slot < Last then
		const TailId = HotIds[Last] :: number
		HotParts[Slot], HotIds[Slot], HotBasis[Slot] = HotParts[Last], TailId, HotBasis[Last]
		HotLastPos[Slot], HotLastOri[Slot], HotIdleFrames[Slot] = HotLastPos[Last], HotLastOri[Last], HotIdleFrames[Last]
		MovingSlotById[TailId] = Slot
	end
	HotParts[Last] = nil :: any
	HotCount = Last - 1
	MovingTierById[RemovedId], MovingSlotById[RemovedId] = 0, 0
end

local function PushSleep(Part: BasePart, Id: number, Basis: number, Pos: Vector3, Ori: Vector3)
	const Next = SleepCount + 1 :: number
	SleepCount = Next
	SleepParts[Next], SleepIds[Next], SleepBasis[Next] = Part, Id, Basis
	SleepLastPos[Next], SleepLastOri[Next] = Pos, Ori
	MovingTierById[Id], MovingSlotById[Id] = 2, Next
end

local function RemoveSleepAt(Slot: number)
	const RemovedId, Last = SleepIds[Slot] :: number, SleepCount :: number
	if Slot < Last then
		const TailId = SleepIds[Last] :: number
		SleepParts[Slot], SleepIds[Slot], SleepBasis[Slot] = SleepParts[Last], TailId, SleepBasis[Last]
		SleepLastPos[Slot], SleepLastOri[Slot] = SleepLastPos[Last], SleepLastOri[Last]
		MovingSlotById[TailId] = Slot
	end
	SleepParts[Last] = nil :: any
	SleepCount = Last - 1
	MovingTierById[RemovedId], MovingSlotById[RemovedId] = 0, 0
end

-- Functions --
-- ============================================================================
-- 1. SHAPE, TRANSFORM & TEXTURE RESOLUTION
-- ============================================================================

--[=[
	Returns whether `TargetInstance` belongs to a player character model.

	@param TargetInstance Instance -- Candidate instance.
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
	return AncestorModel ~= nil and Players:GetPlayerFromCharacter(AncestorModel) ~= nil
end

--[=[
	Resolves `(ShapeId, Size, BasisMode, Position, Orientation)` for a `BasePart` without `CFrame` allocations.

	@param Part BasePart -- Target workspace part.
	@return (number, Vector3, number, Vector3, Vector3) -- `(ShapeId, Size, BasisMode, Position, Orientation)`.
]=]
function EcsStorageHelper.GetShapeLayout(Part: BasePart): (number, Vector3, number, Vector3, Vector3)
	const Size, Pos, Ori = Part.Size, Part.Position, Part.Orientation

	const ShapeIdAttr = Part:GetAttribute("ShapeId")
	if typeof(ShapeIdAttr) == "number" and VerticeFile.IdToShape[ShapeIdAttr] ~= nil then
		return ShapeIdAttr, Size, BASIS_NORMAL, Pos, Ori
	end
	const ShapeNameAttr = Part:GetAttribute("Shape")
	if typeof(ShapeNameAttr) == "string" and VerticeFile.ShapeToId[ShapeNameAttr] ~= nil then
		return VerticeFile.ShapeToId[ShapeNameAttr], Size, BASIS_NORMAL, Pos, Ori
	end
	if CollectionService:HasTag(Part, PLANE_TAG) then
		return SHAPE_PLANE, Size, BASIS_NORMAL, Pos, Ori
	end

	local IsWedge = (Part:IsA("WedgePart") or Part:IsA("CornerWedgePart")) :: boolean
	local PartShape: Enum.PartType? = nil
	if Part:IsA("Part") then
		PartShape = Part.Shape
		if PartShape == Enum.PartType.Wedge or PartShape == Enum.PartType.CornerWedge then
			IsWedge = true
		end
	end
	if IsWedge then
		return SHAPE_WEDGE, Size, BASIS_WEDGE, Pos, Ori
	end
	if PartShape == Enum.PartType.Ball then
		return SHAPE_SPHERE, Size, BASIS_NORMAL, Pos, Ori
	end
	if PartShape == Enum.PartType.Cylinder then
		return SHAPE_CYLINDER, Vector3.new(Size.Y, Size.X, Size.Z), BASIS_CYLINDER, Pos, Ori
	end
	return SHAPE_CUBE, Size, BASIS_NORMAL, Pos, Ori
end

--[=[
	Writes position, orientation, and shape-transformed basis vectors directly from native `Vector3`s.

	@param PosBuf buffer -- Target position component buffer.
	@param OriBuf buffer -- Target orientation component buffer.
	@param DirBuf buffer -- Target direction basis buffer.
	@param Id number -- 1-based entity ID.
	@param Pos Vector3 -- World position.
	@param Ori Vector3 -- Euler orientation in degrees.
	@param BasisMode number -- Basis adjustment mode (`BASIS_NORMAL`, `BASIS_WEDGE`, or `BASIS_CYLINDER`).
	@param SetBuf buffer? -- Optional settings buffer to update `IsAabb` bit `6`.
]=]
function EcsStorageHelper.WriteTransformBuffers(
	PosBuf: buffer, OriBuf: buffer, DirBuf: buffer, Id: number, Pos: Vector3, Ori: Vector3, BasisMode: number, SetBuf: buffer?
)
	const CompOff, DirOff = (Id - 1) * POSITION_STRIDE, (Id - 1) * DIRECTION_STRIDE
	buffer.writef32(PosBuf, CompOff, Pos.X); buffer.writef32(PosBuf, CompOff + 4, Pos.Y); buffer.writef32(PosBuf, CompOff + 8, Pos.Z)
	const OX, OY, OZ = Ori.X, Ori.Y, Ori.Z
	buffer.writef32(OriBuf, CompOff, OX); buffer.writef32(OriBuf, CompOff + 4, OY); buffer.writef32(OriBuf, CompOff + 8, OZ)

	local RX, RY, RZ, UX, UY, UZ, LX, LY, LZ = 1, 0, 0, 0, 1, 0, 0, 0, -1
	if OX ~= 0 or OY ~= 0 or OZ ~= 0 then
		const RadX, RadY, RadZ = OX * DEG_TO_RAD, OY * DEG_TO_RAD, OZ * DEG_TO_RAD
		const CX, SX, CY, SY, CZ, SZ = math.cos(RadX), math.sin(RadX), math.cos(RadY), math.sin(RadY), math.cos(RadZ), math.sin(RadZ)
		RX, RY, RZ = CY * CZ + SY * SX * SZ, CX * SZ, -SY * CZ + CY * SX * SZ
		UX, UY, UZ = -CY * SZ + SY * SX * CZ, CX * CZ, SY * SZ + CY * SX * CZ
		LX, LY, LZ = -SY * CX, SX, -CY * CX
	end

	if BasisMode == BASIS_WEDGE then
		RX, RY, RZ, LX, LY, LZ = -RX, -RY, -RZ, -LX, -LY, -LZ
	elseif BasisMode ~= BASIS_NORMAL then
		RX, RY, RZ, UX, UY, UZ, LX, LY, LZ = UX, UY, UZ, RX, RY, RZ, -LX, -LY, -LZ
	end
	buffer.writef32(DirBuf, DirOff, RX); buffer.writef32(DirBuf, DirOff + 4, RY); buffer.writef32(DirBuf, DirOff + 8, RZ)
	buffer.writef32(DirBuf, DirOff + 12, UX); buffer.writef32(DirBuf, DirOff + 16, UY); buffer.writef32(DirBuf, DirOff + 20, UZ)
	buffer.writef32(DirBuf, DirOff + 24, LX); buffer.writef32(DirBuf, DirOff + 28, LY); buffer.writef32(DirBuf, DirOff + 32, LZ)
	if SetBuf ~= nil then
		SettingsComponent.SetIsAabb(Id, SetBuf, SettingsComponent.IsIdentityBasis(RX, RY, RZ, UX, UY, UZ, LX, LY, LZ))
	end
end

-- ============================================================================
-- 2. TWO-TIER MOVING-PART TRACKING & TEXTURE RESOLUTION
-- ============================================================================

--[=[
	Registers an unanchored part into the two-tier (`Hot` / `Sleep`) `Vector3` transform tracker.

	@param Part BasePart -- Unanchored workspace part.
	@param Id number -- 1-based entity ID.
	@param BasisMode number -- Basis adjustment mode.
	@param InitialPos Vector3 -- Initial part position.
	@param InitialOri Vector3 -- Initial part orientation.
	@param AllowInitialSleep boolean -- Whether grounded parts may start in `Sleep`.
]=]
function EcsStorageHelper.TrackMovingPart(
	Part: BasePart, Id: number, BasisMode: number, InitialPos: Vector3, InitialOri: Vector3, AllowInitialSleep: boolean
)
	if AllowInitialSleep and Part:IsGrounded() then
		PushSleep(Part, Id, BasisMode, InitialPos, InitialOri)
	else
		PushHot(Part, Id, BasisMode, InitialPos, InitialOri)
	end
end

--[=[
	Removes an entity slot from `Hot` or `Sleep` moving-part tracking in $O(1)$ time.

	@param Id number -- 1-based entity ID.
]=]
function EcsStorageHelper.UntrackMovingPart(Id: number)
	const Tier = MovingTierById[Id] :: number
	if Tier == 1 then
		RemoveHotAt(MovingSlotById[Id])
	elseif Tier == 2 then
		RemoveSleepAt(MovingSlotById[Id])
	end
end

--[=[
	Resets all moving-part tracking arrays up to `PrevEntityCount`.

	@param PrevEntityCount number -- Previous high-water entity count.
]=]
function EcsStorageHelper.ClearMovingParts(PrevEntityCount: number)
	table.clear(HotParts); table.clear(HotLastPos); table.clear(HotLastOri)
	table.clear(SleepParts); table.clear(SleepLastPos); table.clear(SleepLastOri)
	for Id = 1, PrevEntityCount do
		MovingTierById[Id], MovingSlotById[Id] = 0, 0
	end
	HotCount, SleepCount, SleepCursor, SleepTick = 0, 0, 1, 0
end

--[=[
	Steps the two-tier `Vector3` tracker without `CFrame` userdata or per-frame `Parent` polling.

	@param Storage EcsTypes.EcsStorageTable -- Target ECS storage table.
]=]
function EcsStorageHelper.StepMovingParts(Storage: EcsTypes.EcsStorageTable)
	const PosBuf, OriBuf, DirBuf, SetBuf = Storage.Position, Storage.Orientation, Storage.Direction, Storage.Settings
	const PreHotSleepCount = SleepCount :: number
	for Slot = HotCount, 1, -1 do
		const Part = HotParts[Slot]
		const Pos, Ori = Part.Position, Part.Orientation
		const OriChanged = (Ori ~= HotLastOri[Slot]) :: boolean
		if Pos ~= HotLastPos[Slot] or OriChanged then
			const Id = HotIds[Slot] :: number
			HotLastPos[Slot], HotLastOri[Slot], HotIdleFrames[Slot] = Pos, Ori, 0
			if OriChanged then
				EcsStorageHelper.WriteTransformBuffers(PosBuf, OriBuf, DirBuf, Id, Pos, Ori, HotBasis[Slot], SetBuf)
			else
				const CompOff = (Id - 1) * POSITION_STRIDE :: number
				buffer.writef32(PosBuf, CompOff, Pos.X); buffer.writef32(PosBuf, CompOff + 4, Pos.Y); buffer.writef32(PosBuf, CompOff + 8, Pos.Z)
			end
			SettingsComponent.MarkDirty(Id, Storage)
			continue
		end

		const NextIdle = HotIdleFrames[Slot] + 1 :: number
		if NextIdle >= HOT_SLEEP_THRESHOLD then
			const Id, Basis = HotIds[Slot], HotBasis[Slot]
			RemoveHotAt(Slot)
			PushSleep(Part, Id, Basis, Pos, Ori)
		else
			HotIdleFrames[Slot] = NextIdle
		end
	end

	SleepTick += 1
	const CheckOri = (SleepTick % 4 == 0) :: boolean
	const MaxPolls = math.min(SLEEP_POLL_BUDGET, PreHotSleepCount) :: number
	local Polled = 0 :: number
	while Polled < MaxPolls and SleepCount > 0 do
		Polled += 1
		if SleepCursor > SleepCount then
			SleepCursor = 1
		end
		const Slot = SleepCursor :: number
		const Part = SleepParts[Slot]
		const Pos = Part.Position
		const PosChanged = (Pos ~= SleepLastPos[Slot]) :: boolean
		const Ori = if PosChanged or CheckOri then Part.Orientation else SleepLastOri[Slot]
		const OriChanged = (Ori ~= SleepLastOri[Slot]) :: boolean
		if not PosChanged and not OriChanged then
			SleepCursor = Slot + 1
			continue
		end

		const Id, Basis = SleepIds[Slot], SleepBasis[Slot]
		RemoveSleepAt(Slot)
		if OriChanged then
			EcsStorageHelper.WriteTransformBuffers(PosBuf, OriBuf, DirBuf, Id, Pos, Ori, Basis, SetBuf)
		else
			const CompOff = (Id - 1) * POSITION_STRIDE :: number
			buffer.writef32(PosBuf, CompOff, Pos.X); buffer.writef32(PosBuf, CompOff + 4, Pos.Y); buffer.writef32(PosBuf, CompOff + 8, Pos.Z)
		end
		SettingsComponent.MarkDirty(Id, Storage)
		PushHot(Part, Id, Basis, Pos, Ori)
	end
end

--[=[
	Resolves the 1-based renderer texture ID (`0` = untextured) for a `BasePart`.

	@param Part BasePart -- Target workspace part.
	@return number -- Texture ID (`0` when untextured).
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
