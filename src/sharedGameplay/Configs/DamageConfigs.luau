local DamageConfigs = {}

DamageConfigs.MaxHealth = 100

DamageConfigs.AttackDamage = 20
DamageConfigs.HeadshotMultiplier = 2 -- applied when the ray hits a part named "Head"
DamageConfigs.AttackRange = 200 -- studs, the server raycast never goes further than this
DamageConfigs.AttackCooldown = 0.4 -- seconds between attacks

-- the validation stuff (tolerances, rate limits, kicking) lives in src/server/ValidationConfigs.luau
-- on purpose, this file is readable by the client

return DamageConfigs