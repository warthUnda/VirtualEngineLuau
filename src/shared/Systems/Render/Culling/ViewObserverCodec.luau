--!strict
--!native
--!optimize 2

--[=[
	@class ViewObserverCodec
	Packs, throttles, unpacks, and orthonormalizes 56-byte camera observer payloads
	for server-side per-viewer frustum culling.
]=]

const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage
const RunService = game:GetService("RunService") :: RunService

const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const ConfigsFolder = SharedFolder:WaitForChild("Configs")
const RenderConfig = require(ConfigsFolder:WaitForChild("RenderConfig"))
const CameraConfig = require(game:GetService("ReplicatedStorage"):WaitForChild("SharedGameplay"):WaitForChild("Configs"):WaitForChild("CameraConfig"))
const PlayerConfig = require(game:GetService("ReplicatedStorage"):WaitForChild("SharedGameplay"):WaitForChild("Configs"):WaitForChild("PlayerConfig"))
const CameraStore = if RunService:IsClient()
	then require(SharedFolder:WaitForChild("SubSystems"):WaitForChild("Camera"):WaitForChild("CameraStore"))
	else nil

const DEFAULT_CAMERA_FOV = CameraConfig.DefaultCameraFOV :: number
const PLAYER_EYE_OFFSET = PlayerConfig.PlayerEyeOffset :: number
const OBSERVER_SYNC_INTERVAL = PlayerConfig.ObserverSyncInterval :: number
const OBSERVER_HEARTBEAT_INTERVAL = PlayerConfig.ObserverHeartbeatInterval :: number
const OBSERVER_MIN_POS_DELTA_SQ = PlayerConfig.ObserverMinPositionDeltaSq :: number
const OBSERVER_MIN_LOOK_DELTA_SQ = PlayerConfig.ObserverMinLookDeltaSq :: number
const OBSERVER_MIN_FOV_DELTA = PlayerConfig.ObserverMinFovDelta :: number
const OBSERVER_PAYLOAD_BYTES = 56 :: number

export type ObserverSnapshot = {
	OriginX: number, OriginY: number, OriginZ: number,
	LookX: number, LookY: number, LookZ: number,
	UpX: number, UpY: number, UpZ: number,
	RightX: number, RightY: number, RightZ: number,
	ExtraBackPadding: number,
	FovDegrees: number,
}

local ObserverAccumulator = OBSERVER_SYNC_INTERVAL :: number
local HasSentObserver = false :: boolean
local LastSentClock = 0 :: number
local LastSentOriginX, LastSentOriginY, LastSentOriginZ = 0 :: number, 0 :: number, 0 :: number
local LastSentLookX, LastSentLookY, LastSentLookZ = 0 :: number, 0 :: number, -1 :: number
local LastSentFov = DEFAULT_CAMERA_FOV :: number
const ClientObserverPayload = buffer.create(OBSERVER_PAYLOAD_BYTES) :: buffer

local ViewObserverCodec = {
	ObserverPayloadBytes = OBSERVER_PAYLOAD_BYTES,
}

function ViewObserverCodec.ComputeBackPadding(CamPos: Vector3, PlayerPosition: Vector3): number
	const DiffX = CamPos.X - PlayerPosition.X :: number
	const DiffY = CamPos.Y - (PlayerPosition.Y + PLAYER_EYE_OFFSET) :: number
	const DiffZ = CamPos.Z - PlayerPosition.Z :: number
	return math.sqrt(DiffX * DiffX + DiffY * DiffY + DiffZ * DiffZ) * (RenderConfig.CullingPaddingAmount :: number)
end

function ViewObserverCodec.WriteObserverPayload(
	PayloadBuffer: buffer,
	CamPos: Vector3,
	Look: Vector3,
	Up: Vector3,
	Right: Vector3,
	ExtraBackPadding: number,
	CamFov: number
): boolean
	if typeof(PayloadBuffer) ~= "buffer" or buffer.len(PayloadBuffer) < OBSERVER_PAYLOAD_BYTES then
		return false
	end
	buffer.writef32(PayloadBuffer, 0, CamPos.X)
	buffer.writef32(PayloadBuffer, 4, CamPos.Y)
	buffer.writef32(PayloadBuffer, 8, CamPos.Z)
	buffer.writef32(PayloadBuffer, 12, Look.X)
	buffer.writef32(PayloadBuffer, 16, Look.Y)
	buffer.writef32(PayloadBuffer, 20, Look.Z)
	buffer.writef32(PayloadBuffer, 24, Up.X)
	buffer.writef32(PayloadBuffer, 28, Up.Y)
	buffer.writef32(PayloadBuffer, 32, Up.Z)
	buffer.writef32(PayloadBuffer, 36, Right.X)
	buffer.writef32(PayloadBuffer, 40, Right.Y)
	buffer.writef32(PayloadBuffer, 44, Right.Z)
	buffer.writef32(PayloadBuffer, 48, ExtraBackPadding)
	buffer.writef32(PayloadBuffer, 52, CamFov)
	return true
end

function ViewObserverCodec.PackClientObserverState(PayloadBuffer: buffer, PlayerPosition: Vector3): boolean
	if not CameraStore or buffer.len(PayloadBuffer) < OBSERVER_PAYLOAD_BYTES then
		return false
	end

	const CamTable = CameraStore.GetCameraTable()
	const CamCFrame = CamTable.CameraCFrame :: CFrame
	const CamPos = CamCFrame.Position :: Vector3
	const Look = CamCFrame.LookVector :: Vector3
	const Up = CamCFrame.UpVector :: Vector3
	const Right = CamCFrame.RightVector :: Vector3
	const CamFov = (CamTable.CameraFOV or DEFAULT_CAMERA_FOV) :: number

	const Dx, Dy, Dz = CamPos.X - LastSentOriginX, CamPos.Y - LastSentOriginY, CamPos.Z - LastSentOriginZ
	const PosDistSq = Dx * Dx + Dy * Dy + Dz * Dz :: number
	const Lx, Ly, Lz = Look.X - LastSentLookX, Look.Y - LastSentLookY, Look.Z - LastSentLookZ
	const LookDiffSq = Lx * Lx + Ly * Ly + Lz * Lz :: number

	const NowClock = os.clock() :: number
	if
		HasSentObserver
		and (NowClock - LastSentClock) < OBSERVER_HEARTBEAT_INTERVAL
		and PosDistSq < OBSERVER_MIN_POS_DELTA_SQ
		and LookDiffSq < OBSERVER_MIN_LOOK_DELTA_SQ
		and math.abs(CamFov - LastSentFov) < OBSERVER_MIN_FOV_DELTA
	then
		return false
	end

	HasSentObserver = true
	LastSentClock = NowClock
	LastSentOriginX, LastSentOriginY, LastSentOriginZ = CamPos.X, CamPos.Y, CamPos.Z
	LastSentLookX, LastSentLookY, LastSentLookZ = Look.X, Look.Y, Look.Z
	LastSentFov = CamFov

	const ExtraBackPadding = ViewObserverCodec.ComputeBackPadding(CamPos, PlayerPosition)
	return ViewObserverCodec.WriteObserverPayload(PayloadBuffer, CamPos, Look, Up, Right, ExtraBackPadding, CamFov)
end

function ViewObserverCodec.StepObserverSync(DeltaTime: number, PlayerPosition: Vector3): buffer?
	ObserverAccumulator += DeltaTime
	if ObserverAccumulator < OBSERVER_SYNC_INTERVAL then
		return nil
	end
	ObserverAccumulator = 0
	if ViewObserverCodec.PackClientObserverState(ClientObserverPayload, PlayerPosition) then
		return ClientObserverPayload
	end
	return nil
end

function ViewObserverCodec.UnpackAndValidateObserver(PayloadBuffer: buffer): (boolean, ObserverSnapshot?)
	if typeof(PayloadBuffer) ~= "buffer" or buffer.len(PayloadBuffer) < OBSERVER_PAYLOAD_BYTES then
		return false, nil
	end

	const OriginX, OriginY, OriginZ =
		buffer.readf32(PayloadBuffer, 0), buffer.readf32(PayloadBuffer, 4), buffer.readf32(PayloadBuffer, 8)
	const LookX, LookY, LookZ =
		buffer.readf32(PayloadBuffer, 12), buffer.readf32(PayloadBuffer, 16), buffer.readf32(PayloadBuffer, 20)
	const UpX, UpY, UpZ =
		buffer.readf32(PayloadBuffer, 24), buffer.readf32(PayloadBuffer, 28), buffer.readf32(PayloadBuffer, 32)
	const RightX, RightY, RightZ =
		buffer.readf32(PayloadBuffer, 36), buffer.readf32(PayloadBuffer, 40), buffer.readf32(PayloadBuffer, 44)
	const ExtraBackPadding = buffer.readf32(PayloadBuffer, 48) :: number
	const FovDegrees = buffer.readf32(PayloadBuffer, 52) :: number

	const AllFinite = OriginX == OriginX and OriginY == OriginY and OriginZ == OriginZ
		and LookX == LookX and LookY == LookY and LookZ == LookZ
		and UpX == UpX and UpY == UpY and UpZ == UpZ
		and RightX == RightX and RightY == RightY and RightZ == RightZ
		and ExtraBackPadding == ExtraBackPadding and FovDegrees == FovDegrees
		and math.abs(OriginX) < 1e6 and math.abs(OriginY) < 1e6 and math.abs(OriginZ) < 1e6 :: boolean
	if not AllFinite then
		return false, nil
	end

	const LookLenSq = LookX * LookX + LookY * LookY + LookZ * LookZ :: number
	const UpLenSq = UpX * UpX + UpY * UpY + UpZ * UpZ :: number
	const RightLenSq = RightX * RightX + RightY * RightY + RightZ * RightZ :: number
	if LookLenSq < 0.8 or LookLenSq > 1.2 or UpLenSq < 0.8 or UpLenSq > 1.2 or RightLenSq < 0.8 or RightLenSq > 1.2 then
		return false, nil
	end

	const InvLookLen = 1 / math.sqrt(LookLenSq) :: number
	const NormLookX, NormLookY, NormLookZ = LookX * InvLookLen, LookY * InvLookLen, LookZ * InvLookLen
	local OrthoRightX = NormLookY * UpZ - NormLookZ * UpY :: number
	local OrthoRightY = NormLookZ * UpX - NormLookX * UpZ :: number
	local OrthoRightZ = NormLookX * UpY - NormLookY * UpX :: number
	const OrthoRightLenSq = OrthoRightX * OrthoRightX + OrthoRightY * OrthoRightY + OrthoRightZ * OrthoRightZ :: number
	if OrthoRightLenSq < 0.5 then
		return false, nil
	end
	const InvRightLen = 1 / math.sqrt(OrthoRightLenSq) :: number
	OrthoRightX *= InvRightLen
	OrthoRightY *= InvRightLen
	OrthoRightZ *= InvRightLen

	const OrthoUpX = OrthoRightY * NormLookZ - OrthoRightZ * NormLookY :: number
	const OrthoUpY = OrthoRightZ * NormLookX - OrthoRightX * NormLookZ :: number
	const OrthoUpZ = OrthoRightX * NormLookY - OrthoRightY * NormLookX :: number

	return true, {
		OriginX = OriginX, OriginY = OriginY, OriginZ = OriginZ,
		LookX = NormLookX, LookY = NormLookY, LookZ = NormLookZ,
		UpX = OrthoUpX, UpY = OrthoUpY, UpZ = OrthoUpZ,
		RightX = OrthoRightX, RightY = OrthoRightY, RightZ = OrthoRightZ,
		ExtraBackPadding = math.clamp(ExtraBackPadding, 0, 200),
		FovDegrees = math.clamp(FovDegrees, 10, 120),
	}
end

return ViewObserverCodec
