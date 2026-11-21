-- everything the server checks about stuff the client sends lives here,
-- so when we add a new packet we reuse these instead of writing the checks again

local Players = game:GetService("Players")

local ValidationConfigs = require(script.Parent.ValidationConfigs)

type Bucket = {
	Tokens: number,
	LastRefill: number,
}

type StrikeState = {
	Count: number,
	WindowStart: number,
}

-- both are cleaned up when the player leaves
local Buckets: { [Player]: { [string]: Bucket } } = {}
local Strikes: { [Player]: StrikeState } = {}

local InputValidator = {}

-- NaN is the only number that isn't equal to itself, so n == n catches it
local function IsFinite(Number: number): boolean
	return Number == Number and math.abs(Number) ~= math.huge
end

-- only logs, doesn't punish. for things that can happen to honest players too (like lag)
function InputValidator.Reject(Player: Player, Reason: string)
	if ValidationConfigs.WarnOnReject then
		warn("[InputValidator] dropped packet from " .. Player.Name .. ": " .. Reason)
	end
end

-- for stuff an honest client can NEVER send. too many of these and the player is kicked
function InputValidator.Strike(Player: Player, Reason: string)
	InputValidator.Reject(Player, Reason)

	local Now = os.clock()
	local State = Strikes[Player]
	if not State or Now - State.WindowStart > ValidationConfigs.StrikeWindow then
		State = { Count = 0, WindowStart = Now }
		Strikes[Player] = State
	end

	State.Count += 1

	if ValidationConfigs.KickOnStrikes and State.Count >= ValidationConfigs.MaxStrikes then
		Strikes[Player] = nil
		Player:Kick(ValidationConfigs.KickMessage)
	end
end

-- token bucket. returns false if the player is sending this packet too often
-- going over the limit also counts as a strike, an honest client throttles itself
function InputValidator.CheckRate(Player: Player, PacketName: string): boolean
	-- a packet can still arrive from someone who just left, don't make a bucket for them
	if Player.Parent ~= Players then
		return false
	end

	local Limit = ValidationConfigs.RateLimits[PacketName]
	if not Limit then
		-- no limit set for this packet, nothing to enforce
		return true
	end

	local Now = os.clock()
	local PlayerBuckets = Buckets[Player]
	if not PlayerBuckets then
		PlayerBuckets = {}
		Buckets[Player] = PlayerBuckets
	end

	local Bucket = PlayerBuckets[PacketName]
	if not Bucket then
		Bucket = { Tokens = Limit.Burst, LastRefill = Now }
		PlayerBuckets[PacketName] = Bucket
	end

	Bucket.Tokens = math.min(Limit.Burst, Bucket.Tokens + (Now - Bucket.LastRefill) * Limit.PerSecond)
	Bucket.LastRefill = Now

	if Bucket.Tokens < 1 then
		InputValidator.Strike(Player, "rate limit hit on " .. PacketName)
		return false
	end

	Bucket.Tokens -= 1
	return true
end

-- returns the direction as a unit vector, or nil if it's garbage
function InputValidator.GetValidDirection(Direction: any): Vector3?
	if typeof(Direction) ~= "Vector3" then
		return nil
	end

	if not (IsFinite(Direction.X) and IsFinite(Direction.Y) and IsFinite(Direction.Z)) then
		return nil
	end

	-- honest clients send a unit vector (camera LookVector). a zero vector also fails here
	if math.abs(Direction.Magnitude - 1) > ValidationConfigs.DirectionTolerance then
		return nil
	end

	return Direction.Unit
end

function InputValidator.Start()
	Players.PlayerRemoving:Connect(function(Player)
		Buckets[Player] = nil
		Strikes[Player] = nil
	end)
end

return InputValidator