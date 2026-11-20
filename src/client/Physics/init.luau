-- physics module
-- handles physics simulation and collision

local EcsTypes = require(game.ReplicatedStorage.Shared.Types.EcsTypes)
local EcsConfigs = require(game.ReplicatedStorage.Shared.Configs.EcsConfigs)

local Physics = {}
Physics.__index = Physics

export type Physics = typeof(setmetatable(
	{} :: {
		Enabled: boolean,
		-- TODO: add physics state fields (e.g. gravity, tracked bodies, etc.)
	},
	Physics
))

function Physics.new(): Physics
	local self = setmetatable({
		Enabled = false,
	}, Physics)

	return self
end

function Physics:Initialize()
	if self.Enabled then
		return
	end

	-- TODO: set up initial physics state
	self.Enabled = true
end

function Physics:Step(dt: number, EcsTable: EcsTypes.EcsStorageTable)
	if not self.Enabled then
		return
	end

	-- TODO: advance physics simulation by dt seconds
	local function CheckAABB(centerA: Vector3, halfA: Vector3, centerB: Vector3, halfB: Vector3): boolean
		return math.abs(centerA.X - centerB.X) < (halfA.X + halfB.X)
			and math.abs(centerA.Y - centerB.Y) < (halfA.Y + halfB.Y)
			and math.abs(centerA.Z - centerB.Z) < (halfA.Z + halfB.Z)
	end

	local SettingsBuffer = EcsTable.Settings :: buffer
	local PositionBuffer = EcsTable.Position :: buffer
	local SizeBuffer = EcsTable.Size :: buffer
	local OrientationBuffer = EcsTable.Orientation :: buffer

	local SettingsOffset = 0
	local PosOffset = 0
	local SizeOffset = 0
	local OrientationOffset = 0

	for i = 1, EcsConfigs.MaxEntities do
		local Settings = buffer.readu32(SettingsBuffer, SettingsOffset)
		SettingsOffset += 4

		local XPos = buffer.readf32(PositionBuffer, PosOffset)
		PosOffset += 4
		local YPos = buffer.readf32(PositionBuffer, PosOffset)
		PosOffset += 4
		local ZPos = buffer.readf32(PositionBuffer, PosOffset)
		PosOffset += 4

		local XSize = buffer.readf32(SizeBuffer, SizeOffset)
		SizeOffset += 4
		local YSize = buffer.readf32(SizeBuffer, SizeOffset)
		SizeOffset += 4
		local ZSize = buffer.readf32(SizeBuffer, SizeOffset)
		SizeOffset += 4

		local XOri = buffer.readf32(OrientationBuffer, OrientationOffset)
		OrientationOffset += 4
		local YOri = buffer.readf32(OrientationBuffer, OrientationOffset)
		OrientationOffset += 4
		local ZOri = buffer.readf32(OrientationBuffer, OrientationOffset)
		OrientationOffset += 4

		-- TODO: update velocity, position, and check collisions
	end
end

function Physics:Shutdown()
	self.Enabled = false

	-- TODO: clean up physics state
end

return Physics
