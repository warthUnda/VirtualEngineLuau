--!strict
--!optimize 2

--[=[
	@class PlayerServiceHelper
	Player seed extraction, 20-byte state payload pack/unpack validation, and
	`[Right, Up, Look]` horizontal basis computation for `PlayerService`.
]=]

const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const ConfigsFolder = SharedFolder:WaitForChild("Configs")
const PlayerConfig = require(game:GetService("ReplicatedStorage"):WaitForChild("SharedGameplay"):WaitForChild("Configs"):WaitForChild("PlayerConfig"))
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const SettingsComponent = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Ecs"))
const ComponentLibrary = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Ecs"):WaitForChild("ComponentLibrary"))
const VerticeFile = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Render"):WaitForChild("Geometry"):WaitForChild("Vertice"):WaitForChild("VerticeFile"))

const DEFAULT_SPAWN = PlayerConfig.PlayerDefaultSpawnPosition :: Vector3
const DEFAULT_COLOR = PlayerConfig.PlayerDefaultColor :: Color3
const PLAYER_SIZE = PlayerConfig.PlayerRenderSize :: Vector3
const PAYLOAD_BYTES = PlayerConfig.PlayerStatePayloadBytes :: number

export type RegistryEntry = {
	UserId: number,
	OopId: number,
	Name: string,
	ColorR: number,
	ColorG: number,
	ColorB: number,
}

-- Variables --
local CachedSpawnPosition: Vector3? = nil

-- Tables --
local PlayerServiceHelper = {}

local function resolveInitialSpawn(): Vector3
	const Spawn = workspace:FindFirstChildWhichIsA("SpawnLocation", true)
	if Spawn then
		const Computed = Vector3.new(
			Spawn.Position.X,
			Spawn.Position.Y + Spawn.Size.Y * 0.5 + PLAYER_SIZE.Y * 0.5 + 0.1,
			Spawn.Position.Z
		)
		CachedSpawnPosition = Computed
		return Computed
	end
	if CachedSpawnPosition ~= nil then
		return CachedSpawnPosition
	end
	return DEFAULT_SPAWN
end

resolveInitialSpawn()

function PlayerServiceHelper.ComputeHorizontalBasis(LookX: number, LookZ: number): (Vector3, Vector3, Vector3)
	const MagSq = LookX * LookX + LookZ * LookZ :: number
	local NormLX = 0 :: number
	local NormLZ = -1 :: number
	if MagSq > 1e-8 then
		const InvMag = 1 / math.sqrt(MagSq) :: number
		NormLX = LookX * InvMag
		NormLZ = LookZ * InvMag
	end
	const Right = Vector3.new(-NormLZ, 0, NormLX)
	const Up = Vector3.yAxis
	const Look = Vector3.new(NormLX, 0, NormLZ)
	return Right, Up, Look
end

function PlayerServiceHelper.ExtractInitialSeed(
	PlayerInstance: any
): (number, string, number, number, number, number, number, number, number, number)
	const UserId = if type(PlayerInstance.UserId) == "number" then PlayerInstance.UserId else 0 :: number
	const PlayerName = if type(PlayerInstance.Name) == "string" then PlayerInstance.Name else "Player" :: string

	const SpawnPos = resolveInitialSpawn()
	const PosX, PosY, PosZ = SpawnPos.X, SpawnPos.Y, SpawnPos.Z

	const Hue = (math.abs(UserId * 2654435761) % 360) / 360 :: number
	const SeedColor = if UserId ~= 0 then Color3.fromHSV(Hue, 0.65, 0.95) else DEFAULT_COLOR
	return UserId,
		PlayerName,
		PosX,
		PosY,
		PosZ,
		0,
		-1,
		math.round(SeedColor.R * 255),
		math.round(SeedColor.G * 255),
		math.round(SeedColor.B * 255)
end

function PlayerServiceHelper.WriteEntityComponents(
	Record: any,
	EntityId: number,
	Storage: EcsTypes.EcsStorageTable,
	ShouldRender: boolean
)
	const Right: Vector3, Up: Vector3, Look: Vector3 =
		PlayerServiceHelper.ComputeHorizontalBasis(Record.LookX, Record.LookZ)
	ComponentLibrary.AddSettingsComponent(EntityId, Storage)
	ComponentLibrary.SetShouldRender(ShouldRender, EntityId, Storage)
	ComponentLibrary.SetShapeId(VerticeFile.ShapeToId.Cube, EntityId, Storage)
	ComponentLibrary.AddPositionComponent(Vector3.new(Record.PositionX, Record.PositionY, Record.PositionZ), EntityId, Storage)
	ComponentLibrary.AddSizeComponent(PLAYER_SIZE, EntityId, Storage)
	ComponentLibrary.AddDirectionComponent(Right, Up, Look, EntityId, Storage)
	ComponentLibrary.AddVisualComponent(Record.ColorR, Record.ColorG, Record.ColorB, EntityId, Storage, 255)
	SettingsComponent.MarkDirty(EntityId, Storage)
end

function PlayerServiceHelper.PackStatePayload(
	PayloadBuffer: buffer,
	PosX: number,
	PosY: number,
	PosZ: number,
	LookX: number,
	LookZ: number
): boolean
	if typeof(PayloadBuffer) ~= "buffer" or buffer.len(PayloadBuffer) < PAYLOAD_BYTES then
		return false
	end
	const ValidFloats = PosX == PosX and PosY == PosY and PosZ == PosZ and LookX == LookX and LookZ == LookZ
		and math.abs(PosX) < 1e5 and math.abs(PosY) < 1e5 and math.abs(PosZ) < 1e5
		and math.abs(LookX) <= 2 and math.abs(LookZ) <= 2 :: boolean
	if not ValidFloats then
		return false
	end
	buffer.writef32(PayloadBuffer, 0, PosX)
	buffer.writef32(PayloadBuffer, 4, PosY)
	buffer.writef32(PayloadBuffer, 8, PosZ)
	buffer.writef32(PayloadBuffer, 12, LookX)
	buffer.writef32(PayloadBuffer, 16, LookZ)
	return true
end

function PlayerServiceHelper.UnpackStatePayload(
	PayloadBuffer: buffer
): (boolean, number, number, number, number, number)
	if typeof(PayloadBuffer) ~= "buffer" or buffer.len(PayloadBuffer) < PAYLOAD_BYTES then
		return false, 0, 0, 0, 0, -1
	end
	const PosX = buffer.readf32(PayloadBuffer, 0) :: number
	const PosY = buffer.readf32(PayloadBuffer, 4) :: number
	const PosZ = buffer.readf32(PayloadBuffer, 8) :: number
	const LookX = buffer.readf32(PayloadBuffer, 12) :: number
	const LookZ = buffer.readf32(PayloadBuffer, 16) :: number
	const ValidFloats = PosX == PosX and PosY == PosY and PosZ == PosZ and LookX == LookX and LookZ == LookZ
		and math.abs(PosX) < 1e5 and math.abs(PosY) < 1e5 and math.abs(PosZ) < 1e5
		and math.abs(LookX) <= 2 and math.abs(LookZ) <= 2 :: boolean
	if not ValidFloats then
		return false, 0, 0, 0, 0, -1
	end
	return true, PosX, PosY, PosZ, LookX, LookZ
end

return PlayerServiceHelper
