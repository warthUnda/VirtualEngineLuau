--!strict
--!optimize 2

--[=[
	@class EnemyGameObject
	Polymorphic `SpriteGameObject` / `GameObject` subclass for VirtualEngine
	enemies using texture asset `rbxassetid://110227447457956`. Checks BVH line
	of sight to the `Player` OOP object, rotates toward the player when seen,
	fires raycasts at the player to deal damage, and accepts raycast hits.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = script.Parent.Parent.Parent
const SharedSubSystems = SharedFolder:WaitForChild("SubSystems")
const SharedSystems = SharedFolder:WaitForChild("Systems")
const SharedGameplay = ReplicatedStorage:WaitForChild("SharedGameplay")

-- Libraries --
const GameObject = require(script.Parent)
const SpriteGameObject = require(script.Parent:WaitForChild("SpriteGameObject"))
const EnemyGameObjectHelper = require(script.Parent:WaitForChild("EnemyGameObjectHelper"))
const Player = require(SharedSubSystems:WaitForChild("Player"))
const Bvh = require(SharedSystems:WaitForChild("Bvh"))
const EnemyConfigs = require(SharedGameplay:WaitForChild("Configs"):WaitForChild("EnemyConfigs"))

-- Configs --
const DEFAULT_TEXTURE_URL = EnemyConfigs.EnemyTextureUrl :: string
const DEFAULT_TEXTURE_NAME = EnemyConfigs.EnemyTextureName :: string
const DEFAULT_SIZE = EnemyConfigs.EnemySize :: Vector3
const DEFAULT_MAX_HEALTH = EnemyConfigs.EnemyMaxHealth :: number
const DEFAULT_SIGHT_RANGE = EnemyConfigs.EnemySightRange :: number
const DEFAULT_ATTACK_RANGE = EnemyConfigs.EnemyAttackRange :: number
const DEFAULT_DAMAGE = EnemyConfigs.EnemyAttackDamage :: number
const DEFAULT_ATTACK_COOLDOWN = EnemyConfigs.EnemyAttackCooldown :: number
const HIT_FLASH_DURATION = EnemyConfigs.EnemyHitFlashDuration :: number
const PLAYER_BODY_RADIUS = EnemyConfigs.PlayerBodyRadius :: number
const PLAYER_FEET_OFFSET = EnemyConfigs.PlayerFeetOffset :: number
const PLAYER_HEAD_OFFSET = EnemyConfigs.PlayerHeadOffset :: number
const HIT_FLASH_COLOR = Color3.fromRGB(255, 95, 95)

export type EnemyGameObjectProps = SpriteGameObject.SpriteGameObjectProps & {
	MaxHealth: number?,
	SightRange: number?,
	AttackRange: number?,
	Damage: number?,
	AttackCooldown: number?,
}

export type EnemyGameObject = SpriteGameObject.SpriteGameObject & {
	Health: number,
	MaxHealth: number,
	Alive: boolean,
	SightRange: number,
	AttackRange: number,
	Damage: number,
	AttackCooldown: number,
	AttackCooldownTimer: number,
	HitFlashTimer: number,
	BaseColor: Color3,
	CanSeePlayer: boolean,
	CanSeeTarget: (self: EnemyGameObject, TargetPosition: Vector3, BvhRoot: Bvh.Node?) -> boolean,
	FacePosition: (self: EnemyGameObject, TargetPosition: Vector3) -> (),
	TakeDamage: (self: EnemyGameObject, Amount: number) -> number,
	RaycastPlayer: (self: EnemyGameObject, PlayerObj: Player.Player, BvhRoot: Bvh.Node?) -> boolean,
	IntersectRay: (self: EnemyGameObject, Origin: Vector3, Direction: Vector3, MaxDistance: number) -> number?,
	UpdateWithPlayer: (self: EnemyGameObject, Dt: number, PlayerObj: Player.Player, BvhRoot: Bvh.Node?) -> boolean,
}

-- Tables --
local EnemyGameObject = GameObject.Extend(SpriteGameObject, "EnemyGameObject")

-- Functions --

-- ============================================================================
-- 1. CONSTRUCTOR
-- ============================================================================

--[=[
	Constructs a new `EnemyGameObject` inheriting from `SpriteGameObject` and `GameObject`.
	Defaults `TextureUrl` to `rbxassetid://110227447457956` when no texture source is supplied.

	@param Props EnemyGameObjectProps? -- Optional transform, texture, and combat configuration.
	@return EnemyGameObject -- Constructed enemy OOP instance.
]=]
function EnemyGameObject.new(Props: EnemyGameObjectProps?): EnemyGameObject
	const Source = (Props or {}) :: EnemyGameObjectProps
	const HasExplicitTexture = (Source.TextureUrl ~= nil and Source.TextureUrl ~= "")
		or (Source.TextureId ~= nil and Source.TextureId > 0)
		or (Source.TextureName ~= nil and Source.TextureName ~= "")

	const SpriteProps: SpriteGameObject.SpriteGameObjectProps = {
		Position = Source.Position,
		Size = Source.Size or DEFAULT_SIZE,
		Direction = Source.Direction,
		Color = Source.Color,
		Visible = Source.Visible,
		EntityId = Source.EntityId,
		OopId = Source.OopId,
		TextureId = Source.TextureId,
		TextureUrl = if HasExplicitTexture then Source.TextureUrl else DEFAULT_TEXTURE_URL,
		TextureName = Source.TextureName or DEFAULT_TEXTURE_NAME,
		BillboardMode = Source.BillboardMode or "Cylindrical",
		FlipX = Source.FlipX,
		AlphaCutoff = Source.AlphaCutoff,
	}

	const Base = SpriteGameObject.new(SpriteProps) :: any
	setmetatable(Base, EnemyGameObject)

	const MaxHealth = math.max(1, Source.MaxHealth or DEFAULT_MAX_HEALTH) :: number
	Base.ClassName = EnemyGameObject.ClassName
	Base.MaxHealth = MaxHealth
	Base.Health = MaxHealth
	Base.Alive = true
	Base.SightRange = Source.SightRange or DEFAULT_SIGHT_RANGE
	Base.AttackRange = Source.AttackRange or DEFAULT_ATTACK_RANGE
	Base.Damage = Source.Damage or DEFAULT_DAMAGE
	Base.AttackCooldown = Source.AttackCooldown or DEFAULT_ATTACK_COOLDOWN
	Base.AttackCooldownTimer = 0
	Base.HitFlashTimer = 0
	Base.BaseColor = Base.Color
	Base.CanSeePlayer = false

	return Base :: EnemyGameObject
end

-- ============================================================================
-- 2. SIGHT, ROTATION & BIDIRECTIONAL RAYCAST COMBAT
-- ============================================================================

--[=[
	Checks whether this enemy has an unobstructed BVH line of sight to `TargetPosition`.

	@param TargetPosition Vector3 -- Target world position.
	@param BvhRoot Bvh.Node? -- World triangle BVH root.
	@return boolean -- True when visible within `SightRange`.
]=]
function EnemyGameObject:CanSeeTarget(TargetPosition: Vector3, BvhRoot: Bvh.Node?): boolean
	if not self.Alive then
		return false
	end
	const Visible: boolean = EnemyGameObjectHelper.HasLineOfSight(
		self.Position,
		TargetPosition,
		self.SightRange,
		BvhRoot
	)
	return Visible
end

--[=[
	Rotates this enemy's `Direction` vector to face `TargetPosition`.

	@param TargetPosition Vector3 -- World position to face.
]=]
function EnemyGameObject:FacePosition(TargetPosition: Vector3)
	const Delta = TargetPosition - self.Position
	if Delta.Magnitude > 1e-4 then
		self:SetDirection(Delta)
	end
end

--[=[
	Applies `Amount` damage to this enemy, flashing red and hiding when `Health` reaches 0.

	@param Amount number -- Positive damage amount.
	@return number -- Actual damage dealt.
]=]
function EnemyGameObject:TakeDamage(Amount: number): number
	if not self.Alive or Amount ~= Amount or Amount <= 0 then
		return 0
	end
	const NewHealth = math.max(0, self.Health - Amount) :: number
	const Dealt = self.Health - NewHealth :: number
	self.Health = NewHealth
	self.HitFlashTimer = HIT_FLASH_DURATION
	self.Color = HIT_FLASH_COLOR

	if NewHealth <= 0 then
		self.Alive = false
		self.Visible = false
		self.CanSeePlayer = false
	end
	return Dealt
end

--[=[
	Fires a raycast from this enemy toward the `Player` OOP object and deals damage on hit.

	@param PlayerObj Player.Player -- Target Player OOP object.
	@param BvhRoot Bvh.Node? -- World triangle BVH root for wall occlusion.
	@return boolean -- True when the raycast hit the player and dealt damage.
]=]
function EnemyGameObject:RaycastPlayer(PlayerObj: Player.Player, BvhRoot: Bvh.Node?): boolean
	if not self.Alive or not PlayerObj:IsAlive() then
		return false
	end
	const PlayerPos = PlayerObj:GetPosition()
	const AimDelta = PlayerPos - self.Position
	const HitDist = EnemyGameObjectHelper.RaycastPlayerBox(
		self.Position,
		AimDelta,
		self.AttackRange,
		PlayerPos,
		PLAYER_BODY_RADIUS,
		PLAYER_FEET_OFFSET,
		PLAYER_HEAD_OFFSET,
		BvhRoot
	)
	if HitDist == nil then
		return false
	end
	PlayerObj:TakeDamage(self.Damage)
	return true
end

--[=[
	Intersects a world ray against this enemy's hitbox when alive.

	@param Origin Vector3 -- Ray origin.
	@param Direction Vector3 -- Ray direction.
	@param MaxDistance number -- Maximum ray distance.
	@return number? -- Closest hit distance within `MaxDistance`, or `nil`.
]=]
function EnemyGameObject:IntersectRay(Origin: Vector3, Direction: Vector3, MaxDistance: number): number?
	if not self.Alive or not self.Visible then
		return nil
	end
	return EnemyGameObjectHelper.IntersectEnemyBounds(Origin, Direction, MaxDistance, self.Position, self.Size)
end

--[=[
	Per-frame enemy update against the `Player` OOP object: decays timers, tests BVH
	line of sight, rotates toward the player if seen, and casts a damage raycast on cooldown.

	@param Dt number -- Frame delta time in seconds.
	@param PlayerObj Player.Player -- Target Player OOP object.
	@param BvhRoot Bvh.Node? -- World triangle BVH root.
	@return boolean -- True when a raycast attack hit the player this frame.
]=]
function EnemyGameObject:UpdateWithPlayer(Dt: number, PlayerObj: Player.Player, BvhRoot: Bvh.Node?): boolean
	if self.HitFlashTimer > 0 then
		self.HitFlashTimer = math.max(0, self.HitFlashTimer - Dt)
		if self.HitFlashTimer <= 0 then
			self.Color = self.BaseColor
		end
	end

	if not self.Alive then
		self.CanSeePlayer = false
		return false
	end

	if self.AttackCooldownTimer > 0 then
		self.AttackCooldownTimer = math.max(0, self.AttackCooldownTimer - Dt)
	end

	if not PlayerObj:IsAlive() then
		self.CanSeePlayer = false
		return false
	end

	const PlayerPos = PlayerObj:GetPosition()
	const SeesPlayer = self:CanSeeTarget(PlayerPos, BvhRoot)
	self.CanSeePlayer = SeesPlayer
	if not SeesPlayer then
		return false
	end

	self:FacePosition(PlayerPos)

	if self.AttackCooldownTimer <= 0 then
		self.AttackCooldownTimer = self.AttackCooldown
		return self:RaycastPlayer(PlayerObj, BvhRoot)
	end

	return false
end

return EnemyGameObject
