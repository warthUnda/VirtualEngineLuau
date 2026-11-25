-- player module
-- handles local player state and lifecycle

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Bvh = require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Systems"):WaitForChild("Bvh"))
local MovementApplier = require(script.MovementApplier)

local MOVE_SPEED = 16

export type PlayerData = {
	Position: Vector3,
	Orientation: Vector3,
	Direction: Vector3,
}

local SingletonData: PlayerData = {
	Position = Vector3.zero,
	Orientation = Vector3.zero,
	Direction = Vector3.zero,
}

local Player = {}
Player.__index = Player

-- shared singleton table accessible across modules
Player.Data = SingletonData

export type Player = typeof(setmetatable(
	{} :: {
		Enabled: boolean,
		Data: PlayerData,
	},
	Player
))

function Player.new(): Player
	local self = setmetatable({
		Enabled = false,
		Data = SingletonData,
	}, Player)

	return self
end

function Player.GetData(): PlayerData
	return SingletonData
end

function Player:Initialize(initialPosition: Vector3?, initialOrientation: Vector3?, initialDirection: Vector3?)
	if self.Enabled then
		return
	end

	SingletonData.Position = initialPosition or Vector3.zero
	SingletonData.Orientation = initialOrientation or Vector3.zero
	SingletonData.Direction = initialDirection or Vector3.new(0, 0, -1)

	-- TODO: set up initial player state
	self.Enabled = true
end

function Player:Step(dt: number, BvhRoot: Bvh.Node?)
	if not self.Enabled then
		return
	end

	local moveDir, upOffset = MovementApplier.Step(SingletonData.Position, BvhRoot)
	if moveDir.Magnitude > 0 then
		SingletonData.Direction = moveDir
		SingletonData.Position += moveDir * MOVE_SPEED * dt
	end

	if upOffset > 0 then
		SingletonData.Position += Vector3.new(0, upOffset, 0)
	end
end

function Player:Shutdown()
	self.Enabled = false

	SingletonData.Position = Vector3.zero
	SingletonData.Orientation = Vector3.zero
	SingletonData.Direction = Vector3.zero
end

return Player
