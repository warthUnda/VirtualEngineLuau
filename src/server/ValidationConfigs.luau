-- server only on purpose. anything in src/shared can be read by the client,
-- and we don't want exploiters knowing exactly how much slack we give them

local ValidationConfigs = {}

-- the client sends a unit vector, if the length is off by more than this the packet is garbage
ValidationConfigs.DirectionTolerance = 0.1

-- a little slack so a laggy but honest player doesn't get their shots eaten
ValidationConfigs.CooldownTolerance = 0.05

-- token buckets per packet. PerSecond is how fast tokens come back, Burst is how many can be saved up
-- an honest client is already throttled by its own cooldown so it should never touch these
ValidationConfigs.RateLimits = {
	Attack = { PerSecond = 5, Burst = 5 },
}

-- strikes are for stuff an honest client can never send (garbage data, flooding)
-- too many inside the window and the player gets kicked
ValidationConfigs.MaxStrikes = 15
ValidationConfigs.StrikeWindow = 30 -- seconds
ValidationConfigs.KickOnStrikes = true
ValidationConfigs.KickMessage = "Kicked for sending invalid data to the server."

-- turn this on while testing so rejected packets show up in the output
ValidationConfigs.WarnOnReject = false

return ValidationConfigs