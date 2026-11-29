--!strict
--!native
--!optimize 2

--[=[
	@class InputValidator
	Centralized server-side anti-cheat boundary: token-bucket rate limiting,
	NaN/Inf sanitization, buffer envelope bounds verification, entity ownership
	checks, and automatic strike escalation.
]=]

const Players = game:GetService("Players") :: Players

const ValidationConfigs = require(script.Parent:WaitForChild("ValidationConfigs"))

type Bucket = {
	Tokens: number,
	LastRefill: number,
}

type StrikeState = {
	Count: number,
	WindowStart: number,
}

const DEFAULT_MAX_COORDINATE = ValidationConfigs.MaxCoordinateMagnitude :: number
const DEFAULT_MAX_PAYLOAD = ValidationConfigs.MaxPayloadBytes :: number

const Buckets: { [Player]: { [string]: Bucket } } = {}
const Strikes: { [Player]: StrikeState } = {}
local Started = false :: boolean

local InputValidator = {}

local function isFinite(Number: number): boolean
	return Number == Number and math.abs(Number) ~= math.huge
end

function InputValidator.IsFiniteNumber(Value: any, MaxAbs: number?): boolean
	if type(Value) ~= "number" or not isFinite(Value) then
		return false
	end
	if MaxAbs ~= nil and math.abs(Value) > MaxAbs then
		return false
	end
	return true
end

function InputValidator.IsFiniteVector3(Vec: any, MaxAbs: number?): boolean
	if typeof(Vec) ~= "Vector3" then
		return false
	end
	const Limit = (MaxAbs or DEFAULT_MAX_COORDINATE) :: number
	return isFinite(Vec.X) and isFinite(Vec.Y) and isFinite(Vec.Z)
		and math.abs(Vec.X) <= Limit and math.abs(Vec.Y) <= Limit and math.abs(Vec.Z) <= Limit
end

function InputValidator.IsValidBufferSize(Payload: any, ExactBytes: number?, MinBytes: number?, MaxBytes: number?): boolean
	if typeof(Payload) ~= "buffer" then
		return false
	end
	const Len = buffer.len(Payload) :: number
	if ExactBytes ~= nil then
		return Len == ExactBytes
	end
	const Lower = (MinBytes or 1) :: number
	const Upper = (MaxBytes or DEFAULT_MAX_PAYLOAD) :: number
	return Len >= Lower and Len <= Upper
end

function InputValidator.Reject(PlayerObject: Player, Reason: string)
	if ValidationConfigs.WarnOnReject then
		warn("[InputValidator] dropped packet from " .. PlayerObject.Name .. ": " .. Reason)
	end
end

function InputValidator.Strike(PlayerObject: Player, Reason: string)
	InputValidator.Reject(PlayerObject, Reason)

	const Now = os.clock() :: number
	local State = Strikes[PlayerObject]
	if not State or Now - State.WindowStart > ValidationConfigs.StrikeWindow then
		State = { Count = 0, WindowStart = Now }
		Strikes[PlayerObject] = State
	end

	State.Count += 1
	if ValidationConfigs.KickOnStrikes and State.Count >= ValidationConfigs.MaxStrikes then
		Strikes[PlayerObject] = nil
		if typeof(PlayerObject) == "Instance" and PlayerObject.Parent == Players then
			PlayerObject:Kick(ValidationConfigs.KickMessage)
		end
	end
end

function InputValidator.CheckRate(PlayerObject: Player, PacketName: string): boolean
	if typeof(PlayerObject) == "Instance" and PlayerObject.Parent ~= Players then
		return false
	end

	const Limit = ValidationConfigs.RateLimits[PacketName]
	if not Limit then
		return true
	end

	const Now = os.clock() :: number
	local PlayerBuckets = Buckets[PlayerObject]
	if not PlayerBuckets then
		PlayerBuckets = {}
		Buckets[PlayerObject] = PlayerBuckets
	end

	local Bucket = PlayerBuckets[PacketName]
	if not Bucket then
		Bucket = { Tokens = Limit.Burst, LastRefill = Now }
		PlayerBuckets[PacketName] = Bucket
	end

	Bucket.Tokens = math.min(Limit.Burst, Bucket.Tokens + (Now - Bucket.LastRefill) * Limit.PerSecond)
	Bucket.LastRefill = Now

	if Bucket.Tokens < 1 then
		InputValidator.Strike(PlayerObject, "rate limit hit on " .. PacketName)
		return false
	end

	Bucket.Tokens -= 1
	return true
end

function InputValidator.ValidateBufferEnvelope(
	PlayerObject: Player,
	PacketName: string,
	Payload: any,
	ExactBytes: number?,
	MinBytes: number?,
	MaxBytes: number?
): boolean
	if not InputValidator.CheckRate(PlayerObject, PacketName) then
		return false
	end
	if not InputValidator.IsValidBufferSize(Payload, ExactBytes, MinBytes, MaxBytes) then
		InputValidator.Strike(PlayerObject, "invalid buffer envelope on " .. PacketName)
		return false
	end
	return true
end

function InputValidator.ValidateEntityOwnership(PlayerObject: Player, RecordOwner: Player?, Reason: string?): boolean
	if RecordOwner == nil or RecordOwner ~= PlayerObject then
		InputValidator.Strike(PlayerObject, Reason or "unauthorized entity ownership")
		return false
	end
	return true
end

function InputValidator.GetValidDirection(Direction: any): Vector3?
	if typeof(Direction) ~= "Vector3" then
		return nil
	end
	if not (isFinite(Direction.X) and isFinite(Direction.Y) and isFinite(Direction.Z)) then
		return nil
	end
	if math.abs(Direction.Magnitude - 1) > ValidationConfigs.DirectionTolerance then
		return nil
	end
	return Direction.Unit
end

function InputValidator.Start()
	if Started then
		return
	end
	Started = true
	Players.PlayerRemoving:Connect(function(PlayerObject: Player)
		Buckets[PlayerObject] = nil
		Strikes[PlayerObject] = nil
	end)
end

return InputValidator
