-- server only on purpose, anything in src/shared can be read by the client
-- and exploiters shouldn't know how much slack we give them

local ValidationConfigs = {}

-- client sends a unit vector, if the length is off by more than this it's garbage
ValidationConfigs.DirectionTolerance = 0.1

-- tiny bit of slack so laggy players don't get their shots eaten
ValidationConfigs.CooldownTolerance = 0.05

-- token buckets per packet
-- PerSecond = how fast tokens come back, Burst = how many can be stored
-- honest clients throttle themselves so they shouldn't ever hit these
ValidationConfigs.RateLimits = {
	Attack = { PerSecond = 5, Burst = 5 },
	-- a client only asks once when it starts
	RequestHealth = { PerSecond = 0.5, Burst = 2 },
}

-- strikes are for stuff an honest client can't send (garbage data, flooding)
-- too many in the window = kick
ValidationConfigs.MaxStrikes = 15
ValidationConfigs.StrikeWindow = 30 -- seconds
ValidationConfigs.KickOnStrikes = true
ValidationConfigs.KickMessage = "Kicked for sending invalid data to the server."

-- turn on while testing to see dropped packets in the output
ValidationConfigs.WarnOnReject = false

return ValidationConfigs