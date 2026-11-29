--!strict
--!native
--!optimize 2

const Players = game:GetService("Players") :: Players
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage
const ServerScriptService = game:GetService("ServerScriptService") :: ServerScriptService

Players.CharacterAutoLoads = false

const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const ServerGameplay = ServerScriptService:WaitForChild("ServerGameplay")

const EcsConfigs = require(SharedFolder:WaitForChild("Configs"):WaitForChild("EcsConfigs"))
const ControllerTheory = require(SharedFolder:WaitForChild("Systems"):WaitForChild("ControllerTheory"))
const InputValidator = require(script.Parent:WaitForChild("InputValidator"))
const Replicator = require(script.Parent:WaitForChild("Replication"):WaitForChild("Replicator"))
const DamageService = require(ServerGameplay:WaitForChild("Combat"):WaitForChild("DamageService"))

InputValidator.Start()
ControllerTheory.Initialize()
DamageService.Start()

if EcsConfigs.ReplicationEnabled then
	Replicator.Start()
end

print("[VirtualEngine] Server started | ReplicationEnabled:", EcsConfigs.ReplicationEnabled)
