--!strict
--!native
--!optimize 2

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Libraries --
const EcsConfigs = require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Configs"):WaitForChild("EcsConfigs"))

-- Configs --
const SETTINGS_STRIDE = EcsConfigs.SettingsStride :: number
const ALL_FACES_MASK = 0x3F :: number

-- Tables --
const FACE_TOKEN_TO_MASK: { [string]: number } = {
	front = 0x01,
	["+z"] = 0x01,
	back = 0x02,
	["-z"] = 0x02,
	top = 0x04,
	upper = 0x04,
	["+y"] = 0x04,
	bottom = 0x08,
	lower = 0x08,
	["-y"] = 0x08,
	right = 0x10,
	["+x"] = 0x10,
	left = 0x20,
	["-x"] = 0x20,
	all = 0x3F,
	none = 0x00,
}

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

--[=[
	Resolves the 6-bit cube `FaceMask` (`0..63`) from `BasePart` attributes:
	`FaceMask` (number), `VisibleFaces` (comma/space-separated face names), or
	individual `FaceFront`/`FaceBack`/`FaceTop`/`FaceBottom`/`FaceRight`/`FaceLeft` booleans.
	@param Part BasePart -- Source workspace part.
	@return number -- 6-bit face visibility mask (defaults to `0x3F` = all 6 faces).
]=]
function EcsBitfieldHelper.ResolvePartFaceMask(Part: BasePart): number
	const RawMask = Part:GetAttribute("FaceMask")
	if typeof(RawMask) == "number" then
		return EcsBitfieldHelper.SanitizeUInt(RawMask, ALL_FACES_MASK)
	end

	const VisibleAttr = Part:GetAttribute("VisibleFaces")
	if typeof(VisibleAttr) == "string" then
		local Mask = 0 :: number
		for Token: string in string.gmatch(string.lower(VisibleAttr), "[%a%+%-]+") do
			const Bit = FACE_TOKEN_TO_MASK[Token]
			if Bit ~= nil then
				Mask = bit32.bor(Mask, Bit)
			end
		end
		return Mask
	end

	local Mask = ALL_FACES_MASK :: number
	if Part:GetAttribute("FaceFront") == false then Mask = bit32.band(Mask, bit32.bnot(0x01)) end
	if Part:GetAttribute("FaceBack") == false then Mask = bit32.band(Mask, bit32.bnot(0x02)) end
	if Part:GetAttribute("FaceTop") == false then Mask = bit32.band(Mask, bit32.bnot(0x04)) end
	if Part:GetAttribute("FaceBottom") == false then Mask = bit32.band(Mask, bit32.bnot(0x08)) end
	if Part:GetAttribute("FaceRight") == false then Mask = bit32.band(Mask, bit32.bnot(0x10)) end
	if Part:GetAttribute("FaceLeft") == false then Mask = bit32.band(Mask, bit32.bnot(0x20)) end
	return Mask
end

--[=[
	Resolves whether `Part` should cast planar shadows from `ShadowToggle` / `CastShadow`
	attributes, falling back to `Part.CastShadow`.
	@param Part BasePart -- Source workspace part.
	@return boolean -- True when shadow casting is enabled.
]=]
function EcsBitfieldHelper.ResolvePartCastShadow(Part: BasePart): boolean
	const ShadowToggleAttr = Part:GetAttribute("ShadowToggle")
	if typeof(ShadowToggleAttr) == "boolean" then
		return ShadowToggleAttr
	end
	const CastShadowAttr = Part:GetAttribute("CastShadow")
	if typeof(CastShadowAttr) == "boolean" then
		return CastShadowAttr
	end
	return Part.CastShadow
end

return EcsBitfieldHelper
