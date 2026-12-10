--!strict
--!native
--!optimize 2

--[=[
	@class WorkspaceCleanup
	Deletes non-essential workspace children (`BasePart`, `Model`, `Folder`, etc.)
	after a configured delay once ECS ingestion has completed.
]=]

-- Services --
const Players = game:GetService("Players") :: Players
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")

-- Libraries --
const EcsConfigs = require(SharedFolder:WaitForChild("Configs"):WaitForChild("EcsConfigs"))

-- Configs --
const CLEANUP_DELAY = EcsConfigs.WorkspaceCleanupDelay :: number

-- Variables --
local Scheduled = false :: boolean

-- Tables --
local WorkspaceCleanup = {}

-- Functions --
-- ============================================================================
-- 1. WORKSPACE INSTANCE FILTERING & DELAYED CLEANUP
-- ============================================================================

--[=[
	Returns whether a workspace child should be destroyed during cleanup.
	Preserves `Terrain`, `Camera`, and active player character models.

	@param Child Instance -- Candidate child instance under workspace.
	@return boolean -- True if the instance should be destroyed.
]=]
function WorkspaceCleanup.ShouldDestroyInstance(Child: Instance): boolean
	if Child == workspace.Terrain or Child:IsA("Terrain") then
		return false
	end
	if Child == workspace.CurrentCamera or Child:IsA("Camera") then
		return false
	end
	if Players:GetPlayerFromCharacter(Child) ~= nil then
		return false
	end
	return true
end

--[=[
	Destroys all eligible children under `TargetRoot` (defaults to `workspace`).

	@param TargetRoot Instance? -- Optional container override for isolated tests.
	@return number -- Count of top-level children destroyed.
]=]
function WorkspaceCleanup.ClearWorkspace(TargetRoot: Instance?): number
	const Root = (TargetRoot or workspace) :: Instance
	local DestroyedCount = 0 :: number
	for _, Child: Instance in ipairs(Root:GetChildren()) do
		if WorkspaceCleanup.ShouldDestroyInstance(Child) then
			Child:Destroy()
			DestroyedCount += 1
		end
	end
	return DestroyedCount
end

--[=[
	Schedules a one-shot cleanup of `workspace` after `DelaySeconds` (defaults to `EcsConfigs.WorkspaceCleanupDelay`).

	@param DelaySeconds number? -- Optional override delay in seconds.
]=]
function WorkspaceCleanup.ScheduleCleanup(DelaySeconds: number?)
	if Scheduled then
		return
	end
	Scheduled = true
	const Delay = if DelaySeconds ~= nil then math.max(0, DelaySeconds) else CLEANUP_DELAY :: number
	task.delay(Delay, function()
		WorkspaceCleanup.ClearWorkspace(workspace)
	end)
end

return WorkspaceCleanup
