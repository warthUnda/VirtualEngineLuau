--!strict
--!native
--!optimize 2

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Libraries --
const EcsConfigs = require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Configs"):WaitForChild("EcsConfigs"))

-- Configs --
const CAPACITY = bit32.lshift(1, EcsConfigs.OopIdBitCount :: number) :: number

export type OopPoolState = {
	OopList: { any },
	EntityIdByOopId: buffer,
	FreeSlots: buffer,
	AllocatedFlags: buffer,
	FreeCount: number,
	NextOopId: number,
}

-- Buffers
const SharedEntityIdByOopId = buffer.create(CAPACITY * 4)
const SharedFreeSlots = buffer.create(CAPACITY * 4)
const SharedAllocatedFlags = buffer.create(CAPACITY)

-- Tables --
local OopModule = {}

OopModule.Capacity = CAPACITY
OopModule.MaxOopObjects = CAPACITY - 1 :: number

OopModule.OopList = table.create(CAPACITY) :: { any }
OopModule.SharedPool = {
	OopList = OopModule.OopList,
	EntityIdByOopId = SharedEntityIdByOopId,
	FreeSlots = SharedFreeSlots,
	AllocatedFlags = SharedAllocatedFlags,
	FreeCount = 0,
	NextOopId = 1,
} :: OopPoolState

-- Functions --

--[=[
	Creates an isolated `OopPoolState` for unit testing without mutating `OopModule.OopList`.

	@return OopPoolState -- Isolated OOP slot pool.
]=]
function OopModule.CreatePool(): OopPoolState
	return {
		OopList = table.create(CAPACITY) :: { any },
		EntityIdByOopId = buffer.create(CAPACITY * 4),
		FreeSlots = buffer.create(CAPACITY * 4),
		AllocatedFlags = buffer.create(CAPACITY),
		FreeCount = 0,
		NextOopId = 1,
	}
end

return OopModule
