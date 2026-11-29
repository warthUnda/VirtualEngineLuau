--!strict
--!native
--!optimize 2

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Libraries --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const EcsConfigs = require(SharedFolder:WaitForChild("Configs"):WaitForChild("EcsConfigs"))
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const OopListModule = require(script.Parent:WaitForChild("OopList"))

-- Configs --
const MAX_OOP_OBJECTS = EcsConfigs.MaxOopObjects :: number

-- Tables --
local OopLinkerHelper = {}

-- Functions --

--[=[
	Allocates a free 1-based `OopId` from `Pool` while skipping explicitly reserved IDs (`RT-ECS-02`).

	@param Pool OopListModule.OopPoolState -- Target OOP pool state.
	@return number? -- Allocated `OopId` in `[1, MaxOopObjects]` or `nil` if full.
]=]
function OopLinkerHelper.AllocateOopId(Pool: OopListModule.OopPoolState): number?
	const FreeSlots = Pool.FreeSlots
	const AllocatedFlags = Pool.AllocatedFlags

	while Pool.FreeCount > 0 do
		const TopIdx = Pool.FreeCount - 1
		Pool.FreeCount = TopIdx
		const CandidateId = buffer.readu32(FreeSlots, TopIdx * 4)
		if CandidateId >= 1 and CandidateId <= MAX_OOP_OBJECTS and buffer.readu8(AllocatedFlags, CandidateId) == 0 then
			buffer.writeu8(AllocatedFlags, CandidateId, 1)
			return CandidateId
		end
	end

	while Pool.NextOopId <= MAX_OOP_OBJECTS do
		const CandidateId = Pool.NextOopId
		Pool.NextOopId = CandidateId + 1
		if buffer.readu8(AllocatedFlags, CandidateId) == 0 then
			buffer.writeu8(AllocatedFlags, CandidateId, 1)
			return CandidateId
		end
	end

	return nil
end

--[=[
	Releases an `OopId` back to `Pool` and clears its reverse `EntityIdByOopId` slot.

	@param Pool OopListModule.OopPoolState -- Target OOP pool state.
	@param OopId number -- 1-based OOP slot ID to release.
]=]
function OopLinkerHelper.ReleaseOopId(Pool: OopListModule.OopPoolState, OopId: number)
	if OopId < 1 or OopId > MAX_OOP_OBJECTS then
		return
	end
	Pool.OopList[OopId] = nil
	buffer.writeu32(Pool.EntityIdByOopId, OopId * 4, 0)
	if buffer.readu8(Pool.AllocatedFlags, OopId) ~= 0 then
		buffer.writeu8(Pool.AllocatedFlags, OopId, 0)
		const Count = Pool.FreeCount
		buffer.writeu32(Pool.FreeSlots, Count * 4, OopId)
		Pool.FreeCount = Count + 1
	end
end

--[=[
	Resolves an input (`EntityId`, object table, or class string) into `(ResolvedObject, ClassName)`.

	@param Linker any -- Active `OopLinker` instance.
	@param Value any -- Entity ID number, object table, or class name string.
	@param EcsStorage EcsTypes.EcsStorageTable? -- Optional storage override.
	@return (any, string?) -- `(ResolvedTableOrNil, ClassNameOrNil)`.
]=]
function OopLinkerHelper.ResolveObjectAndClass(
	Linker: any,
	Value: any,
	EcsStorage: EcsTypes.EcsStorageTable?
): (any, string?)
	if type(Value) == "string" then
		return nil, Value
	end

	local ResolvedObj = Value
	if type(Value) == "number" then
		ResolvedObj = Linker:GetOopObjectFromEcs(Value, EcsStorage)
	end

	if type(ResolvedObj) ~= "table" then
		return nil, nil
	end

	const ClassName = ResolvedObj.ClassName
	if type(ClassName) ~= "string" then
		return ResolvedObj, nil
	end
	return ResolvedObj, ClassName
end

return OopLinkerHelper
