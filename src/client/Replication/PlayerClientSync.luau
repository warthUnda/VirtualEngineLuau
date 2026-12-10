--!strict
--!native
--!optimize 2

--[=[
	@class PlayerClientSync
	Client-exclusive `LocalPlayer` registry reconciler and first/third-person ECS
	visibility & transform synchronizer for replicated `PlayerService` records.
]=]

-- Services --
const Players = game:GetService("Players") :: Players
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")

-- Libraries --
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const SettingsComponent = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Ecs"))
const ComponentLibrary = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Ecs"):WaitForChild("ComponentLibrary"))
const PlayerService =
	require(SharedFolder:WaitForChild("SubSystems"):WaitForChild("Player"):WaitForChild("PlayerService"))

-- Tables --
const ClientRecordsByUserId = {} :: { [number]: PlayerService.PlayerRecord }
const ClientRecordsByOopId = {} :: { [number]: PlayerService.PlayerRecord }

local PlayerClientSync = {}

-- Functions --

--[=[
	Finds the live client ECS entity slot bound to `OopId` via `OopLinker` or linear fallback.

	@param Storage EcsTypes.EcsStorageTable -- Client ECS storage.
	@param Linker any -- Active client `OopLinker` instance.
	@param OopId number -- Target replicated `OopId`.
	@return number -- Client `EntityId`, or `0` when not yet replicated.
]=]
function PlayerClientSync.FindEntityByOopId(Storage: EcsTypes.EcsStorageTable, Linker: any, OopId: number): number
	if OopId <= 0 then
		return 0
	end
	if Linker ~= nil then
		const BoundId = Linker:GetEntityIdFromOopId(OopId) :: number
		if
			BoundId > 0
			and ComponentLibrary.IsAlive(BoundId, Storage)
			and ComponentLibrary.GetOopId(BoundId, Storage) == OopId
		then
			return BoundId
		end
	end
	const MaxSlots = math.min(Storage.EntityCount or 0, buffer.len(Storage.Settings) // 4) :: number
	for EntityId = 1, MaxSlots do
		if ComponentLibrary.IsAlive(EntityId, Storage) and ComponentLibrary.GetOopId(EntityId, Storage) == OopId then
			return EntityId
		end
	end
	return 0
end

--[=[
	Applies replicated `PlayerRegistryEvent` entries into client `OopLinker` slots and
	suppresses rendering of the local player's replicated body by default.

	@param Entries { PlayerService.RegistryEntry } -- Replicated player registry entries.
	@param Storage EcsTypes.EcsStorageTable -- Client ECS storage.
	@param Linker any? -- Client `OopLinker` instance.
	@param LocalUserIdOverride number? -- Optional userId override for isolated tests.
]=]
function PlayerClientSync.ApplyRegistryEntries(
	Entries: { PlayerService.RegistryEntry },
	Storage: EcsTypes.EcsStorageTable,
	Linker: any?,
	LocalUserIdOverride: number?
)
	const ActiveLinker = Linker or Storage.OopLinker
	const LocalPlayer = Players.LocalPlayer :: Player?
	const LocalUserId = if LocalUserIdOverride ~= nil
		then LocalUserIdOverride
		else (if LocalPlayer then LocalPlayer.UserId else 0) :: number

	const SeenUserIds = {} :: { [number]: boolean }
	for _, Entry in ipairs(Entries) do
		if type(Entry) ~= "table" or type(Entry.UserId) ~= "number" or type(Entry.OopId) ~= "number" then
			continue
		end
		SeenUserIds[Entry.UserId] = true
		local Record = ClientRecordsByUserId[Entry.UserId]
		if not Record then
			const MatchedPlayer = Players:GetPlayerByUserId(Entry.UserId)
			Record = PlayerService.FromRegistryEntry(
				Entry.UserId,
				Entry.Name or "Player",
				Entry.ColorR or 90,
				Entry.ColorG or 170,
				Entry.ColorB or 255,
				MatchedPlayer
			)
			ClientRecordsByUserId[Entry.UserId] = Record
		end
		Record.OopId = Entry.OopId
		ClientRecordsByOopId[Entry.OopId] = Record

		const EntityId = PlayerClientSync.FindEntityByOopId(Storage, ActiveLinker, Entry.OopId)
		if ActiveLinker ~= nil then
			ActiveLinker:SetOopObjectAtId(Entry.OopId, Record, if EntityId > 0 then EntityId else nil, Storage)
		end
		if EntityId > 0 then
			Record.EntityId = EntityId
			if LocalUserId ~= 0 and Entry.UserId == LocalUserId then
				ComponentLibrary.SetShouldRender(false, EntityId, Storage)
				SettingsComponent.MarkDirty(EntityId, Storage)
			end
		end
	end

	for UserId, Existing in pairs(ClientRecordsByUserId) do
		if not SeenUserIds[UserId] and (Existing.Player == nil or not Existing.Player:IsDescendantOf(Players)) then
			ClientRecordsByOopId[Existing.OopId] = nil
			ClientRecordsByUserId[UserId] = nil
		end
	end
end

--[=[
	Updates the local player's replicated ECS entity transform and visibility (hidden in
	first-person, visible in third-person).

	@param IsVisible boolean -- Whether the local player's body should render.
	@param PosX number -- World X position.
	@param PosY number -- World Y position.
	@param PosZ number -- World Z position.
	@param LookX number -- Horizontal look X component.
	@param LookZ number -- Horizontal look Z component.
	@param Storage EcsTypes.EcsStorageTable -- Client ECS storage.
	@param Linker any? -- Client `OopLinker` instance.
	@param LocalUserIdOverride number? -- Optional userId override for isolated tests.
	@return boolean -- `true` if a live local player ECS entity was updated.
]=]
function PlayerClientSync.SyncLocalPlayerEntity(
	IsVisible: boolean,
	PosX: number,
	PosY: number,
	PosZ: number,
	LookX: number,
	LookZ: number,
	Storage: EcsTypes.EcsStorageTable,
	Linker: any?,
	LocalUserIdOverride: number?
): boolean
	const ActiveLinker = Linker or Storage.OopLinker
	const LocalPlayer = Players.LocalPlayer :: Player?
	const LocalUserId = if LocalUserIdOverride ~= nil
		then LocalUserIdOverride
		else (if LocalPlayer then LocalPlayer.UserId else 0) :: number
	if LocalUserId == 0 then
		return false
	end

	const Record = ClientRecordsByUserId[LocalUserId]
	if not Record or Record.OopId <= 0 then
		return false
	end

	local EntityId = Record.EntityId :: number
	if EntityId <= 0 or not ComponentLibrary.IsAlive(EntityId, Storage) then
		EntityId = PlayerClientSync.FindEntityByOopId(Storage, ActiveLinker, Record.OopId)
		Record.EntityId = EntityId
	end
	if EntityId <= 0 then
		return false
	end

	Record:UpdateTransform(Storage, PosX, PosY, PosZ, LookX, LookZ)
	ComponentLibrary.SetShouldRender(IsVisible, EntityId, Storage)
	SettingsComponent.MarkDirty(EntityId, Storage)
	return true
end

return PlayerClientSync
