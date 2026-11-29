--!strict
--!native
--!optimize 2

--[=[
	@class PlayerService
	ECS + `OopLinker` player entity manager inside `SubSystems/Player/PlayerService`.
]=]

const Players = game:GetService("Players") :: Players
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const PlayerConfig = require(game:GetService("ReplicatedStorage"):WaitForChild("SharedGameplay"):WaitForChild("Configs"):WaitForChild("PlayerConfig"))
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const SettingsComponent = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Ecs"))
const ComponentLibrary = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Ecs"):WaitForChild("ComponentLibrary"))
const PlayerServiceHelper = require(script:WaitForChild("PlayerServiceHelper"))
const PlayerClientSync = require(script:WaitForChild("PlayerClientSync"))

const DEFAULT_SPAWN = PlayerConfig.PlayerDefaultSpawnPosition :: Vector3

export type RegistryEntry = PlayerServiceHelper.RegistryEntry

export type PlayerRecord = {
	ClassName: string, Player: Player?, UserId: number, Name: string,
	EntityId: number, OopId: number, Active: boolean,
	PositionX: number, PositionY: number, PositionZ: number,
	LookX: number, LookY: number, LookZ: number,
	ColorR: number, ColorG: number, ColorB: number,
	BindToStorage: (self: PlayerRecord, Storage: EcsTypes.EcsStorageTable, Linker: any, ShouldRender: boolean?) -> (number, number),
	UpdateTransform: (
		self: PlayerRecord, Storage: EcsTypes.EcsStorageTable,
		PosX: number, PosY: number, PosZ: number, LookX: number, LookZ: number
	) -> (),
	UnbindFromStorage: (self: PlayerRecord, Storage: EcsTypes.EcsStorageTable, Linker: any) -> (),
	GetPosition: (self: PlayerRecord) -> Vector3,
	GetLookVector: (self: PlayerRecord) -> Vector3,
}

const RecordsByPlayer = {} :: { [any]: PlayerRecord }
const RecordsByUserId = {} :: { [number]: PlayerRecord }
const RecordsByOopId = {} :: { [number]: PlayerRecord }
local RegistryChangedCallback: ((Entries: { RegistryEntry }) -> ())? = nil

local PlayerService = {
	PackStatePayload = PlayerServiceHelper.PackStatePayload,
	UnpackStatePayload = PlayerServiceHelper.UnpackStatePayload,
}
PlayerService.__index = PlayerService

function PlayerService:BindToStorage(Storage: EcsTypes.EcsStorageTable, Linker: any, ShouldRender: boolean?): (number, number)
	const EntityId = SettingsComponent.AllocateEntity(Storage) :: number
	if EntityId <= 0 then return 0, 0 end
	PlayerServiceHelper.WriteEntityComponents(self, EntityId, Storage, ShouldRender ~= false)
	const ActiveLinker = Linker or Storage.OopLinker
	local OopId = 0 :: number
	if ActiveLinker ~= nil then
		OopId = (ActiveLinker:AddOopObjectToEcs(self, EntityId, Storage) or 0) :: number
		SettingsComponent.MarkDirty(EntityId, Storage)
	end
	self.EntityId, self.OopId, self.Active = EntityId, OopId, true
	return EntityId, OopId
end

function PlayerService:UpdateTransform(
	Storage: EcsTypes.EcsStorageTable, PosX: number, PosY: number, PosZ: number, LookX: number, LookZ: number
)
	self.PositionX, self.PositionY, self.PositionZ = PosX, PosY, PosZ
	const Right: Vector3, Up: Vector3, Look: Vector3 = PlayerServiceHelper.ComputeHorizontalBasis(LookX, LookZ)
	self.LookX, self.LookY, self.LookZ = Look.X, Look.Y, Look.Z
	if self.EntityId > 0 and ComponentLibrary.IsAlive(self.EntityId, Storage) then
		ComponentLibrary.AddPositionComponent(Vector3.new(PosX, PosY, PosZ), self.EntityId, Storage)
		ComponentLibrary.AddDirectionComponent(Right, Up, Look, self.EntityId, Storage)
		SettingsComponent.MarkDirty(self.EntityId, Storage)
	end
end

function PlayerService:UnbindFromStorage(Storage: EcsTypes.EcsStorageTable, Linker: any)
	self.Active = false
	const EntityId = self.EntityId :: number
	if EntityId > 0 then
		const ActiveLinker = Linker or Storage.OopLinker
		if ActiveLinker ~= nil then ActiveLinker:RemoveOopObjectFromEcs(EntityId, Storage) end
		SettingsComponent.FreeEntity(EntityId, Storage)
		self.EntityId = 0
	end
	self.OopId = 0
end

function PlayerService:GetPosition(): Vector3
	return Vector3.new(self.PositionX, self.PositionY, self.PositionZ)
end

function PlayerService:GetLookVector(): Vector3
	return Vector3.new(self.LookX, self.LookY, self.LookZ)
end

function PlayerService.New(PlayerInstance: any): PlayerRecord
	const UserId, PlayerName, PosX, PosY, PosZ, LookX, LookZ, ColorR, ColorG, ColorB =
		PlayerServiceHelper.ExtractInitialSeed(PlayerInstance)
	const Raw = {
		ClassName = "PlayerService",
		Player = if typeof(PlayerInstance) == "Instance" then PlayerInstance :: Player else nil,
		UserId = UserId, Name = PlayerName, EntityId = 0, OopId = 0, Active = true,
		PositionX = PosX, PositionY = PosY, PositionZ = PosZ,
		LookX = LookX, LookY = 0, LookZ = LookZ,
		ColorR = ColorR, ColorG = ColorG, ColorB = ColorB,
	}
	return (setmetatable(Raw, PlayerService) :: any) :: PlayerRecord
end

function PlayerService.FromRegistryEntry(
	UserId: number, PlayerName: string, ColorR: number, ColorG: number, ColorB: number, PlayerInstance: Player?
): PlayerRecord
	const Raw = {
		ClassName = "PlayerService", Player = PlayerInstance,
		UserId = UserId, Name = PlayerName, EntityId = 0, OopId = 0, Active = true,
		PositionX = DEFAULT_SPAWN.X, PositionY = DEFAULT_SPAWN.Y, PositionZ = DEFAULT_SPAWN.Z,
		LookX = 0, LookY = 0, LookZ = -1,
		ColorR = math.clamp(math.floor(ColorR), 0, 255),
		ColorG = math.clamp(math.floor(ColorG), 0, 255),
		ColorB = math.clamp(math.floor(ColorB), 0, 255),
	}
	return (setmetatable(Raw, PlayerService) :: any) :: PlayerRecord
end

function PlayerService.SetRegistryChangedCallback(Callback: ((Entries: { RegistryEntry }) -> ())?)
	RegistryChangedCallback = Callback
end

function PlayerService.ExportRegistryEntries(): { RegistryEntry }
	const Entries = {} :: { RegistryEntry }
	for _, Record in pairs(RecordsByUserId) do
		if Record.Active and Record.OopId > 0 then
			table.insert(Entries, {
				UserId = Record.UserId, OopId = Record.OopId, Name = Record.Name,
				ColorR = Record.ColorR, ColorG = Record.ColorG, ColorB = Record.ColorB,
			})
		end
	end
	return Entries
end

function PlayerService.RegisterPlayer(PlayerInstance: any, Storage: EcsTypes.EcsStorageTable, Linker: any?): PlayerRecord?
	const Existing = RecordsByPlayer[PlayerInstance]
	if Existing and Existing.Active and Existing.EntityId > 0 then return Existing end
	const Record = PlayerService.New(PlayerInstance)
	const EntityId, OopId = Record:BindToStorage(Storage, Linker, true)
	if EntityId <= 0 then return nil end

	RecordsByPlayer[PlayerInstance] = Record
	if Record.UserId ~= 0 then RecordsByUserId[Record.UserId] = Record end
	if OopId > 0 then RecordsByOopId[OopId] = Record end
	if RegistryChangedCallback then RegistryChangedCallback(PlayerService.ExportRegistryEntries()) end
	return Record
end

function PlayerService.RemovePlayer(PlayerInstance: any, Storage: EcsTypes.EcsStorageTable, Linker: any?)
	const Record = RecordsByPlayer[PlayerInstance]
	if not Record then return end
	RecordsByPlayer[PlayerInstance] = nil
	if Record.UserId ~= 0 and RecordsByUserId[Record.UserId] == Record then RecordsByUserId[Record.UserId] = nil end
	if Record.OopId > 0 and RecordsByOopId[Record.OopId] == Record then RecordsByOopId[Record.OopId] = nil end
	Record:UnbindFromStorage(Storage, Linker)
	if RegistryChangedCallback then RegistryChangedCallback(PlayerService.ExportRegistryEntries()) end
end

function PlayerService.ApplyStatePayload(PlayerInstance: any, PayloadBuffer: buffer, Storage: EcsTypes.EcsStorageTable): boolean
	if typeof(PlayerInstance) == "Instance" and not PlayerInstance:IsDescendantOf(Players) then return false end
	const Valid, PosX, PosY, PosZ, LookX, LookZ = PlayerServiceHelper.UnpackStatePayload(PayloadBuffer)
	if not Valid then return false end
	const Record = RecordsByPlayer[PlayerInstance]
	if not Record or not Record.Active then return false end
	Record:UpdateTransform(Storage, PosX, PosY, PosZ, LookX, LookZ)
	return true
end

function PlayerService.ApplyRegistryEntries(
	Entries: { RegistryEntry }, Storage: EcsTypes.EcsStorageTable, Linker: any?, LocalUserIdOverride: number?
)
	PlayerClientSync.ApplyRegistryEntries(
		RecordsByUserId, RecordsByOopId, PlayerService.FromRegistryEntry,
		Entries, Storage, Linker or Storage.OopLinker, LocalUserIdOverride
	)
end

function PlayerService.SyncLocalPlayerEntity(
	IsVisible: boolean, PosX: number, PosY: number, PosZ: number, LookX: number, LookZ: number,
	Storage: EcsTypes.EcsStorageTable, Linker: any?, LocalUserIdOverride: number?
): boolean
	return PlayerClientSync.SyncLocalPlayerEntity(
		RecordsByUserId, IsVisible, PosX, PosY, PosZ, LookX, LookZ, Storage, Linker or Storage.OopLinker, LocalUserIdOverride
	)
end

function PlayerService.GetPlayerRecord(PlayerInstance: any): PlayerRecord?
	return RecordsByPlayer[PlayerInstance]
end

return PlayerService
