--!strict
--!native
--!optimize 2

--[=[
	@class PlayerClientSync
	Client-side registry synchronization and local-player visibility suppression
	for replicated `PlayerService` ECS entities.
]=]

const Players = game:GetService("Players") :: Players
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const SettingsComponent = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Ecs"))
const ComponentLibrary = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Ecs"):WaitForChild("ComponentLibrary"))
const PlayerServiceHelper = require(script.Parent:WaitForChild("PlayerServiceHelper"))

local PlayerClientSync = {}

function PlayerClientSync.FindEntityByOopId(Storage: EcsTypes.EcsStorageTable, Linker: any, OopId: number): number
	if OopId <= 0 then
		return 0
	end
	if Linker ~= nil then
		const BoundId = Linker:GetEntityIdFromOopId(OopId) :: number
		if BoundId > 0 and ComponentLibrary.IsAlive(BoundId, Storage) and ComponentLibrary.GetOopId(BoundId, Storage) == OopId then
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

function PlayerClientSync.ApplyRegistryEntries(
	RecordsByUserId: { [number]: any },
	RecordsByOopId: { [number]: any },
	CreateRecordFn: (number, string, number, number, number, Player?) -> any,
	Entries: { PlayerServiceHelper.RegistryEntry },
	Storage: EcsTypes.EcsStorageTable,
	Linker: any,
	LocalUserIdOverride: number?
)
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
		local Record = RecordsByUserId[Entry.UserId]
		if not Record then
			const MatchedPlayer = Players:GetPlayerByUserId(Entry.UserId)
			Record = CreateRecordFn(Entry.UserId, Entry.Name or "Player", Entry.ColorR or 90, Entry.ColorG or 170, Entry.ColorB or 255, MatchedPlayer)
			RecordsByUserId[Entry.UserId] = Record
		end
		Record.OopId = Entry.OopId
		RecordsByOopId[Entry.OopId] = Record

		const EntityId = PlayerClientSync.FindEntityByOopId(Storage, Linker, Entry.OopId)
		if Linker ~= nil then
			Linker:SetOopObjectAtId(Entry.OopId, Record, if EntityId > 0 then EntityId else nil, Storage)
		end
		if EntityId > 0 then
			Record.EntityId = EntityId
			if LocalUserId ~= 0 and Entry.UserId == LocalUserId then
				ComponentLibrary.SetShouldRender(false, EntityId, Storage)
				SettingsComponent.MarkDirty(EntityId, Storage)
			end
		end
	end

	for UserId, Existing in pairs(RecordsByUserId) do
		if not SeenUserIds[UserId] and (Existing.Player == nil or not Existing.Player:IsDescendantOf(Players)) then
			RecordsByOopId[Existing.OopId] = nil
			RecordsByUserId[UserId] = nil
		end
	end
end

function PlayerClientSync.SyncLocalPlayerEntity(
	RecordsByUserId: { [number]: any },
	IsVisible: boolean,
	PosX: number,
	PosY: number,
	PosZ: number,
	LookX: number,
	LookZ: number,
	Storage: EcsTypes.EcsStorageTable,
	Linker: any,
	LocalUserIdOverride: number?
): boolean
	const LocalPlayer = Players.LocalPlayer :: Player?
	const LocalUserId = if LocalUserIdOverride ~= nil
		then LocalUserIdOverride
		else (if LocalPlayer then LocalPlayer.UserId else 0) :: number
	if LocalUserId == 0 then
		return false
	end

	const Record = RecordsByUserId[LocalUserId]
	if not Record or Record.OopId <= 0 then
		return false
	end

	local EntityId = Record.EntityId :: number
	if EntityId <= 0 or not ComponentLibrary.IsAlive(EntityId, Storage) then
		EntityId = PlayerClientSync.FindEntityByOopId(Storage, Linker, Record.OopId)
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
