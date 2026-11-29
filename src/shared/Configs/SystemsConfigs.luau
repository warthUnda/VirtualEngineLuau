--!strict
--!native
--!optimize 2

--[=[
	@class SystemsConfigs
	Unified read-only aggregator over `VirtualEngine`'s domain configuration modules.
]=]

const ConfigsFolder = script.Parent

const BvhConfigs = require(ConfigsFolder:WaitForChild("BvhConfigs"))
const ControllerTheoryConfig = require(ConfigsFolder:WaitForChild("ControllerTheoryConfig"))
const EcsConfigs = require(ConfigsFolder:WaitForChild("EcsConfigs"))
const HashGridConfigs = require(ConfigsFolder:WaitForChild("HashGridConfigs"))
const RenderConfig = require(ConfigsFolder:WaitForChild("RenderConfig"))

local SystemsConfigs = {
	Bvh = BvhConfigs,
	ControllerTheory = ControllerTheoryConfig,
	Ecs = EcsConfigs,
	HashGrid = HashGridConfigs,
	Render = RenderConfig,
}

for _, ModuleTable: { [string]: any } in {
	RenderConfig,
	EcsConfigs,
	HashGridConfigs,
	BvhConfigs,
	ControllerTheoryConfig,
} do
	for Key, Value in pairs(ModuleTable) do
		if (SystemsConfigs :: any)[Key] == nil then
			(SystemsConfigs :: any)[Key] = Value
		end
	end
end

return SystemsConfigs
