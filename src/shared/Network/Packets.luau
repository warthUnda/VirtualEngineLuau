local ByteNet = require(game.ReplicatedStorage.Packages.ByteNet)

return ByteNet.defineNamespace("Combat", function()
	return {
		-- client -> server
		-- only a direction, no damage and no target. the server decides everything else
		Attack = ByteNet.definePacket({
			value = ByteNet.struct({
				Direction = ByteNet.vec3,
			}),
		}),

		-- server -> client
		HealthChanged = ByteNet.definePacket({
			value = ByteNet.struct({
				-- float64 because user ids are getting too big for a uint32
				UserId = ByteNet.float64,
				Health = ByteNet.uint16,
			}),
		}),
	}
end)