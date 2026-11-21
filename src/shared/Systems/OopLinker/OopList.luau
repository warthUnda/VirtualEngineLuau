local EcsConfigs = require(game.ReplicatedStorage.Shared.Configs.EcsConfigs)

local OopModule = {}

OopModule.OopList = table.create(EcsConfigs.OopListCapacity) :: { any }

return OopModule
