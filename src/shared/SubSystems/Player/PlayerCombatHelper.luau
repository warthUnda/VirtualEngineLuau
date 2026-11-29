--!strict
--!native
--!optimize 2

--[=[
	@class PlayerCombatHelper
	Stateless health clamping and damage/heal sanitization helpers for the `Player` OOP object.
]=]

-- Tables --
local PlayerCombatHelper = {}

-- Functions --

-- ============================================================================
-- 1. HEALTH & DAMAGE MATH
-- ============================================================================

--[=[
	Computes clamped damage dealt against `CurrentHealth`, rejecting NaN or non-positive amounts.

	@param CurrentHealth number -- Current player health.
	@param Amount number -- Requested damage amount.
	@return (number, number) -- `(ActualDamageDealt, NewHealth)`.
]=]
function PlayerCombatHelper.ComputeDamage(CurrentHealth: number, Amount: number): (number, number)
	if CurrentHealth <= 0 or Amount ~= Amount or Amount <= 0 then
		return 0, math.max(0, CurrentHealth)
	end
	const NewHealth = math.max(0, CurrentHealth - Amount) :: number
	return CurrentHealth - NewHealth, NewHealth
end

--[=[
	Computes clamped health restored toward `MaxHealth`, rejecting NaN or non-positive amounts.

	@param CurrentHealth number -- Current player health.
	@param MaxHealth number -- Maximum player health.
	@param Amount number -- Requested heal amount.
	@return (number, number) -- `(ActualHealed, NewHealth)`.
]=]
function PlayerCombatHelper.ComputeHeal(CurrentHealth: number, MaxHealth: number, Amount: number): (number, number)
	if CurrentHealth <= 0 or Amount ~= Amount or Amount <= 0 then
		return 0, math.max(0, CurrentHealth)
	end
	const NewHealth = math.min(MaxHealth, CurrentHealth + Amount) :: number
	return NewHealth - CurrentHealth, NewHealth
end

return PlayerCombatHelper
