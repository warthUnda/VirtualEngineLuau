local InputValidator = require(script.Parent.InputValidator)
local DamageService = require(script.Parent.DamageService)

-- validator first so its cleanup is connected before any packets can come in
InputValidator.Start()
DamageService.Start()

print("[VirtualEngine] Server started")