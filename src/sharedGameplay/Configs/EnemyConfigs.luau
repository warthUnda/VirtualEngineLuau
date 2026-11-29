--!strict
--!native
--!optimize 2

--[=[
	@class EnemyConfigs
	Shared gameplay constants for the 5 OOP `EnemyGameObject` instances,
	line-of-sight detection, bidirectional raycast combat, and player bounds.
]=]

-- Tables --
local EnemyConfigs = {
	EnemyCount = 5 :: number,
	EnemyTextureUrl = "rbxassetid://110227447457956" :: string,
	EnemyTextureName = "EnemySprite" :: string,
	EnemyMaxHealth = 100 :: number,
	EnemySize = Vector3.new(5, 5, 1) :: Vector3,
	EnemySightRange = 140 :: number,
	EnemyAttackRange = 120 :: number,
	EnemyAttackDamage = 5 :: number,
	EnemyAttackCooldown = 1.0 :: number,
	EnemyHitFlashDuration = 0.15 :: number,
	EnemySpawnRadius = 22 :: number,
	EnemySpawnHeightOffset = 2.5 :: number,

	PlayerBodyRadius = 1.5 :: number,
	PlayerFeetOffset = 3 :: number,
	PlayerHeadOffset = 2 :: number,
	PlayerRespawnDelay = 2.0 :: number,
}

return EnemyConfigs
