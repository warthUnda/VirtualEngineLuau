local ByteNet = require(game.ReplicatedStorage.Packages.ByteNet)

return ByteNet.defineNamespace("Combat", function()
	return {
		-- client -> server
		-- just a direction, the server works out the target and damage
		Attack = ByteNet.definePacket({
			value = ByteNet.struct({
				Direction = ByteNet.vec3,
			}),
		}),

		-- client -> server
		-- sent once when the client starts, server answers with everyones health
		RequestHealth = ByteNet.definePacket({
			value = ByteNet.nothing,
		}),

		-- server -> client
		HealthChanged = ByteNet.definePacket({
			value = ByteNet.struct({
				-- float64 since user ids don't fit in a uint32 anymore
				UserId = ByteNet.float64,
				Health = ByteNet.uint16,
			}),
		}),
	}
end)