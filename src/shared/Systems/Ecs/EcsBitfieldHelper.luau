--!strict
--!native
--!optimize 2

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Libraries --
const EcsConfigs = require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Configs"):WaitForChild("EcsConfigs"))

-- Configs --
const SETTINGS_STRIDE = EcsConfigs.SettingsStride :: number

-- Tables --
local EcsBitfieldHelper = {}

-- Functions --

--[=[
	Reads the raw 32-bit `Settings` word for a 1-based `EntityId`.

	@param Id number -- 1-based entity slot ID.
	@param BitfieldBuffer buffer -- Contiguous settings buffer.
	@return number -- Raw unsigned 32-bit settings register.
]=]
function EcsBitfieldHelper.ReadRaw(Id: number, BitfieldBuffer: buffer): number
	if Id ~= Id or Id < 1 or Id * SETTINGS_STRIDE > buffer.len(BitfieldBuffer) then
		return 0
	end
	return buffer.readu32(BitfieldBuffer, (Id - 1) * SETTINGS_STRIDE)
end

--[=[
	Writes a raw 32-bit `Settings` word for a 1-based `EntityId`.

	@param Id number -- 1-based entity slot ID.
	@param BitfieldBuffer buffer -- Contiguous settings buffer.
	@param Value number -- Unsigned 32-bit settings register to store.
]=]
function EcsBitfieldHelper.WriteRaw(Id: number, BitfieldBuffer: buffer, Value: number)
	if Id ~= Id or Id < 1 or Id * SETTINGS_STRIDE > buffer.len(BitfieldBuffer) then
		return
	end
	buffer.writeu32(BitfieldBuffer, (Id - 1) * SETTINGS_STRIDE, Value)
end

--[=[
	Clamps an arbitrary number to an integer byte `[0, 255]`, converting `NaN` to `Fallback`.

	@param Value number -- Input color or ID channel.
	@param Fallback number -- Default byte when `Value` is `NaN`.
	@return number -- Sanitized integer in `[0, 255]`.
]=]
function EcsBitfieldHelper.SanitizeByte(Value: number, Fallback: number): number
	if Value ~= Value then
		return Fallback
	end
	return math.clamp(math.floor(Value + 0.5), 0, 255)
end

--[=[
	Clamps an integer field to `[0, MaxValue]`, converting `NaN` to `0`.

	@param Value number -- Input unsigned integer field.
	@param MaxValue number -- Inclusive upper bound.
	@return number -- Sanitized integer in `[0, MaxValue]`.
]=]
function EcsBitfieldHelper.SanitizeUInt(Value: number, MaxValue: number): number
	if Value ~= Value then
		return 0
	end
	return math.clamp(math.floor(Value), 0, MaxValue)
end

--[=[
	Reads three contiguous `f32` values into a `Vector3`.

	@param TargetBuffer buffer -- Source component buffer.
	@param Offset number -- 0-based byte offset.
	@return Vector3 -- Constructed vector.
]=]
function EcsBitfieldHelper.ReadVector3(TargetBuffer: buffer, Offset: number): Vector3
	return Vector3.new(
		buffer.readf32(TargetBuffer, Offset),
		buffer.readf32(TargetBuffer, Offset + 4),
		buffer.readf32(TargetBuffer, Offset + 8)
	)
end

return EcsBitfieldHelper
