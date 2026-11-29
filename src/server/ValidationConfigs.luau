--!strict
--!native
--!optimize 2

--[=[
	@class ValidationConfigs
	Server-side rate-limit buckets, numeric tolerances, payload size caps, and
	anti-cheat strike thresholds for `InputValidator`.
]=]

local ValidationConfigs = {}

ValidationConfigs.DirectionTolerance = 0.1 :: number
ValidationConfigs.CooldownTolerance = 0.05 :: number
ValidationConfigs.MaxCoordinateMagnitude = 1e5 :: number
ValidationConfigs.MaxPayloadBytes = 4096 :: number

ValidationConfigs.RateLimits = {
	Attack = { PerSecond = 5, Burst = 5 },
	RequestHealth = { PerSecond = 0.5, Burst = 2 },
	ObserverState = { PerSecond = 25, Burst = 15 },
	PlayerState = { PerSecond = 30, Burst = 15 },
	ReadySync = { PerSecond = 1, Burst = 2 },
	TextureSync = { PerSecond = 1, Burst = 2 },
	PlayerRegistry = { PerSecond = 1, Burst = 2 },
}

ValidationConfigs.MaxStrikes = 15 :: number
ValidationConfigs.StrikeWindow = 30 :: number
ValidationConfigs.KickOnStrikes = true :: boolean
ValidationConfigs.KickMessage = "Kicked for sending invalid data to the server." :: string
ValidationConfigs.WarnOnReject = false :: boolean

return ValidationConfigs
