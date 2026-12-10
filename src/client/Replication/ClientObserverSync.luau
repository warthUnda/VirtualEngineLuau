--!strict
--!native
--!optimize 2

--[=[
	@class ClientObserverSync
	Client-exclusive camera observer delta tracker and throttle packing `CameraStore`
	pose changes into a pre-allocated 56-byte `ViewObserverCodec` buffer.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const ClientFolder = script.Parent.Parent
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const SharedGameplayFolder = ReplicatedStorage:WaitForChild("SharedGameplay")

-- Libraries --
const CameraConfig = require(SharedGameplayFolder:WaitForChild("Configs"):WaitForChild("CameraConfig"))
const PlayerConfig = require(SharedGameplayFolder:WaitForChild("Configs"):WaitForChild("PlayerConfig"))
const ViewObserverCodec =
	require(SharedFolder:WaitForChild("Systems"):WaitForChild("Render"):WaitForChild("Culling"):WaitForChild("ViewObserverCodec"))
const CameraStore = require(ClientFolder:WaitForChild("SubSystems"):WaitForChild("Camera"):WaitForChild("CameraStore"))

-- Configs --
const DEFAULT_CAMERA_FOV = CameraConfig.DefaultCameraFOV :: number
const OBSERVER_SYNC_INTERVAL = PlayerConfig.ObserverSyncInterval :: number
const OBSERVER_HEARTBEAT_INTERVAL = PlayerConfig.ObserverHeartbeatInterval :: number
const OBSERVER_MIN_POS_DELTA_SQ = PlayerConfig.ObserverMinPositionDeltaSq :: number
const OBSERVER_MIN_LOOK_DELTA_SQ = PlayerConfig.ObserverMinLookDeltaSq :: number
const OBSERVER_MIN_FOV_DELTA = PlayerConfig.ObserverMinFovDelta :: number
const OBSERVER_PAYLOAD_BYTES = ViewObserverCodec.ObserverPayloadBytes :: number

-- Variables --
local ObserverAccumulator = OBSERVER_SYNC_INTERVAL :: number
local HasSentObserver = false :: boolean
local LastSentClock = 0 :: number
local LastSentOriginX = 0 :: number
local LastSentOriginY = 0 :: number
local LastSentOriginZ = 0 :: number
local LastSentLookX = 0 :: number
local LastSentLookY = 0 :: number
local LastSentLookZ = -1 :: number
local LastSentFov = DEFAULT_CAMERA_FOV :: number

-- Buffers
const ClientObserverPayload = buffer.create(OBSERVER_PAYLOAD_BYTES) :: buffer

-- Tables --
local ClientObserverSync = {}

-- Functions --

--[=[
	Packs the active `CameraStore` pose into `PayloadBuffer` when position, look direction,
	FOV, or heartbeat thresholds have been exceeded.

	@param PayloadBuffer buffer -- Destination buffer (`>= 56` bytes).
	@param PlayerPosition Vector3 -- Current local player world position.
	@return boolean -- `true` if a new observer snapshot was packed.
]=]
function ClientObserverSync.PackClientObserverState(PayloadBuffer: buffer, PlayerPosition: Vector3): boolean
	if buffer.len(PayloadBuffer) < OBSERVER_PAYLOAD_BYTES then
		return false
	end

	const CamTable = CameraStore.GetCameraTable()
	const CamCFrame = CamTable.CameraCFrame :: CFrame
	const CamPos = CamCFrame.Position :: Vector3
	const Look = CamCFrame.LookVector :: Vector3
	const Up = CamCFrame.UpVector :: Vector3
	const Right = CamCFrame.RightVector :: Vector3
	const CamFov = (CamTable.CameraFOV or DEFAULT_CAMERA_FOV) :: number

	const Dx: number, Dy: number, Dz: number =
		CamPos.X - LastSentOriginX, CamPos.Y - LastSentOriginY, CamPos.Z - LastSentOriginZ
	const PosDistSq = Dx * Dx + Dy * Dy + Dz * Dz :: number
	const Lx: number, Ly: number, Lz: number =
		Look.X - LastSentLookX, Look.Y - LastSentLookY, Look.Z - LastSentLookZ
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

--[=[
	Advances the client observer sync timer and returns the packed 56-byte payload when due.

	@param DeltaTime number -- Frame delta time in seconds.
	@param PlayerPosition Vector3 -- Current local player world position.
	@return buffer? -- Packed observer buffer when ready to transmit, or `nil`.
]=]
function ClientObserverSync.StepObserverSync(DeltaTime: number, PlayerPosition: Vector3): buffer?
	ObserverAccumulator += DeltaTime
	if ObserverAccumulator < OBSERVER_SYNC_INTERVAL then
		return nil
	end
	ObserverAccumulator = 0
	if ClientObserverSync.PackClientObserverState(ClientObserverPayload, PlayerPosition) then
		return ClientObserverPayload
	end
	return nil
end

return ClientObserverSync
