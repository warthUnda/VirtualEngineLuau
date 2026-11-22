local Players = game:GetService("Players")
local ServerScriptService = game:GetService("ServerScriptService")

Players.CharacterAutoLoads = false

local ServerGameplay = ServerScriptService:WaitForChild("ServerGameplay")

local InputValidator = require(script.Parent.InputValidator)
local DamageService = require(ServerGameplay:WaitForChild("Combat"):WaitForChild("DamageService"))

-- validator first so its cleanup is connected before any packets can come in
InputValidator.Start()
DamageService.Start()

print("[VirtualEngine] Server started")