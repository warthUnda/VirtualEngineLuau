--!strict
--!native
--!optimize 2

--[=[
	@class ViewObserverCodec
	Stateless 56-byte camera observer wire codec shared by Server (`PlayerCuller`,
	`Replicator`) and Client (`ClientObserverSync`), encoding camera origin,
	orthonormal basis (`Look`, `Up`, `Right`), back-padding, and vertical FOV.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const ConfigsFolder = SharedFolder:WaitForChild("Configs")

-- Libraries --
const RenderConfig = require(ConfigsFolder:WaitForChild("RenderConfig"))
const PlayerConfig =
	require(ReplicatedStorage:WaitForChild("SharedGameplay"):WaitForChild("Configs"):WaitForChild("PlayerConfig"))

-- Configs --
const PLAYER_EYE_OFFSET = PlayerConfig.PlayerEyeOffset :: number
const OBSERVER_PAYLOAD_BYTES = 56 :: number

export type ObserverSnapshot = {
	OriginX: number,
	OriginY: number,
	OriginZ: number,
	LookX: number,
	LookY: number,
	LookZ: number,
	UpX: number,
	UpY: number,
	UpZ: number,
	RightX: number,
	RightY: number,
	RightZ: number,
	ExtraBackPadding: number,
	FovDegrees: number,
}

-- Tables --
local ViewObserverCodec = {
	ObserverPayloadBytes = OBSERVER_PAYLOAD_BYTES,
}

-- Functions --

--[=[
	Computes extra near-plane back-padding from third-person camera offset relative
	to `PlayerPosition` eye height.

	@param CamPos Vector3 -- Camera world position.
	@param PlayerPosition Vector3 -- Player center world position.
	@return number -- Extra back-padding distance in studs.
]=]
function ViewObserverCodec.ComputeBackPadding(CamPos: Vector3, PlayerPosition: Vector3): number
	const DiffX = CamPos.X - PlayerPosition.X :: number
	const DiffY = CamPos.Y - (PlayerPosition.Y + PLAYER_EYE_OFFSET) :: number
	const DiffZ = CamPos.Z - PlayerPosition.Z :: number
	return math.sqrt(DiffX * DiffX + DiffY * DiffY + DiffZ * DiffZ) * (RenderConfig.CullingPaddingAmount :: number)
end

--[=[
	Writes a 56-byte camera observer state packet into `PayloadBuffer`.

	@param PayloadBuffer buffer -- Destination buffer (`>= 56` bytes).
	@param CamPos Vector3 -- Camera world position.
	@param Look Vector3 -- Camera unit look vector.
	@param Up Vector3 -- Camera unit up vector.
	@param Right Vector3 -- Camera unit right vector.
	@param ExtraBackPadding number -- Extra rear culling padding in studs.
	@param CamFov number -- Vertical field of view in degrees.
	@return boolean -- `true` when written successfully.
]=]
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

--[=[
	Unpacks, sanitizes, and re-orthonormalizes an incoming 56-byte observer buffer.

	@param PayloadBuffer buffer -- Incoming network payload buffer.
	@return (boolean, ObserverSnapshot?) -- `(IsValid, SanitizedSnapshot)`.
]=]
function ViewObserverCodec.UnpackAndValidateObserver(PayloadBuffer: buffer): (boolean, ObserverSnapshot?)
	if typeof(PayloadBuffer) ~= "buffer" or buffer.len(PayloadBuffer) < OBSERVER_PAYLOAD_BYTES then
		return false, nil
	end

	const OriginX: number, OriginY: number, OriginZ: number =
		buffer.readf32(PayloadBuffer, 0), buffer.readf32(PayloadBuffer, 4), buffer.readf32(PayloadBuffer, 8)
	const LookX: number, LookY: number, LookZ: number =
		buffer.readf32(PayloadBuffer, 12), buffer.readf32(PayloadBuffer, 16), buffer.readf32(PayloadBuffer, 20)
	const UpX: number, UpY: number, UpZ: number =
		buffer.readf32(PayloadBuffer, 24), buffer.readf32(PayloadBuffer, 28), buffer.readf32(PayloadBuffer, 32)
	const RightX: number, RightY: number, RightZ: number =
		buffer.readf32(PayloadBuffer, 36), buffer.readf32(PayloadBuffer, 40), buffer.readf32(PayloadBuffer, 44)
	const ExtraBackPadding = buffer.readf32(PayloadBuffer, 48) :: number
	const FovDegrees = buffer.readf32(PayloadBuffer, 52) :: number

	const AllFinite = OriginX == OriginX
		and OriginY == OriginY
		and OriginZ == OriginZ
		and LookX == LookX
		and LookY == LookY
		and LookZ == LookZ
		and UpX == UpX
		and UpY == UpY
		and UpZ == UpZ
		and RightX == RightX
		and RightY == RightY
		and RightZ == RightZ
		and ExtraBackPadding == ExtraBackPadding
		and FovDegrees == FovDegrees
		and math.abs(OriginX) < 1e6
		and math.abs(OriginY) < 1e6
		and math.abs(OriginZ) < 1e6 :: boolean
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
	const NormLookX: number, NormLookY: number, NormLookZ: number =
		LookX * InvLookLen, LookY * InvLookLen, LookZ * InvLookLen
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
		OriginX = OriginX,
		OriginY = OriginY,
		OriginZ = OriginZ,
		LookX = NormLookX,
		LookY = NormLookY,
		LookZ = NormLookZ,
		UpX = OrthoUpX,
		UpY = OrthoUpY,
		UpZ = OrthoUpZ,
		RightX = OrthoRightX,
		RightY = OrthoRightY,
		RightZ = OrthoRightZ,
		ExtraBackPadding = math.clamp(ExtraBackPadding, 0, 200),
		FovDegrees = math.clamp(FovDegrees, 10, 120),
	}
end

return ViewObserverCodec
