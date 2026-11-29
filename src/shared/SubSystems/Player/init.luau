-- controls the movement, gravity and jump of the local player

local replicatedstorage = game:GetService("ReplicatedStorage")

local systems = replicatedstorage:WaitForChild("Shared"):WaitForChild("Systems")
local bvh = require(systems:WaitForChild("Bvh"))
local hashgrid = require(systems:WaitForChild("HashGrid"))
local movementapplier =
	require(script:WaitForChild("Physics"):WaitForChild("Controller"):WaitForChild("MovementApplier"))
local collision = require(script.Collision)

local move_speed = 16
local jump_speed = 60
local max_step_time = 1 / 20

export type PlayerData = {
	Position: Vector3,
	Orientation: Vector3,
	Direction: Vector3,
	VelocityY: number,
	Grounded: boolean,
}

local singletondata: PlayerData = {
	Position = Vector3.zero,
	Orientation = Vector3.zero,
	Direction = Vector3.zero,
	VelocityY = 0,
	Grounded = false,
}

local player = {}
player.__index = player
player.Data = singletondata

export type Player = typeof(setmetatable(
	{} :: {
		Enabled: boolean,
		Data: PlayerData,
	},
	player
))

function player.new(): Player
	return setmetatable({
		Enabled = false,
		Data = singletondata,
	}, player)
end

function player.GetData(): PlayerData
	return singletondata
end

function player:Initialize(initialposition: Vector3?, initialorientation: Vector3?, initialdirection: Vector3?)
	if self.Enabled then
		return
	end

	singletondata.Position = initialposition or Vector3.zero
	singletondata.Orientation = initialorientation or Vector3.zero
	singletondata.Direction = initialdirection or Vector3.new(0, 0, -1)
	singletondata.VelocityY = 0
	singletondata.Grounded = false
	self.Enabled = true
end

function player:Step(dt: number, bvhroot: bvh.Node?, grid: hashgrid.HashGrid?)
	if not self.Enabled then
		return
	end

	dt = math.min(dt, max_step_time)

	local movedirection = movementapplier.step()
	if movedirection.Magnitude > 0 then
		singletondata.Direction = movedirection
	end

	if movementapplier.consumejumprequest() and singletondata.Grounded then
		singletondata.VelocityY = jump_speed
		singletondata.Grounded = false
	end

	local wanted = singletondata.Position + movedirection * move_speed * dt
	singletondata.Position, singletondata.VelocityY, singletondata.Grounded =
		collision.Resolve(wanted, singletondata.VelocityY, movedirection, dt, bvhroot, grid)
end

function player:Shutdown()
	self.Enabled = false
	singletondata.Position = Vector3.zero
	singletondata.Orientation = Vector3.zero
	singletondata.Direction = Vector3.zero
	singletondata.VelocityY = 0
	singletondata.Grounded = false
end

return player
