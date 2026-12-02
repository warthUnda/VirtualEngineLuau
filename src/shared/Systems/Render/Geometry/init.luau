--!strict
--!native
--!optimize 2

--[=[
	@class Geometry
	Synchronous geometry staging entrypoint combining indexed/linear entity staging
	and planar contact shadow staging.
]=]

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Static References --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const RenderRoot = SharedFolder:WaitForChild("Systems"):WaitForChild("Render")

-- Libraries --
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const RenderEntityStageHelper = require(script:WaitForChild("RenderStage"):WaitForChild("RenderEntityStageHelper"))
const Shadows = require(RenderRoot:WaitForChild("Shadows"))

-- Tables --
local Geometry = {
	StageEntitiesDual = RenderEntityStageHelper.StageEntitiesDual,
	StageIndexedEntities = RenderEntityStageHelper.StageIndexedEntities,
}

-- Functions --
-- ============================================================================
-- 1. SYNCHRONOUS GEOMETRY STAGING
-- ============================================================================

--[=[
	Stages visible entities (indexed or linear) and contact shadows on the calling thread.
	@param State any -- Renderer instance state.
	@param StageStorage EcsTypes.EcsStorageTable -- Source ECS storage table.
	@param SceneStorage EcsTypes.EcsStorageTable -- Full scene ECS storage table for shadow staging.
	@param PackedCount number -- Expanded visible entity count.
	@param RawVisibleCount number -- Raw visible entity count before virtual subdivision.
	@param ClockTimeOverride number? -- Optional time-of-day clock override.
	@return (number, number) -- Staged untextured and textured triangle counts.
]=]
function Geometry.Stage(
	State: any,
	StageStorage: EcsTypes.EcsStorageTable,
	SceneStorage: EcsTypes.EcsStorageTable,
	PackedCount: number,
	RawVisibleCount: number,
	ClockTimeOverride: number?
): (number, number)
	const StageStart = os.clock() :: number
	if PackedCount <= 0 then
		State.StageOutput.UntexCount, State.StageOutput.TexCount = 0, 0
		State.MaxStageCpuTime = os.clock() - StageStart
		State.LastStagedTriangleCount = 0
		return 0, 0
	end

	local UntexCount, TexCount = 0, 0
	if State.UseIndexedStage and State.SortedIds ~= nil then
		UntexCount, TexCount = RenderEntityStageHelper.StageIndexedEntities(
			StageStorage,
			State.SortedIds,
			PackedCount,
			State.SubScratch,
			State.CameraFrame,
			State.StageScratch,
			State.StageOutput
		)
	else
		UntexCount, TexCount = RenderEntityStageHelper.StageEntitiesDual(
			StageStorage,
			State.CameraFrame,
			State.StageScratch,
			State.StageOutput,
			PackedCount
		)
	end
	if State.CullBvh ~= nil and RawVisibleCount > 0 then
		Shadows.Stage(
			State.CullBvh,
			SceneStorage,
			RawVisibleCount,
			State.CameraFrame,
			State.StageScratch,
			State.StageOutput,
			ClockTimeOverride
		)
		UntexCount = State.StageOutput.UntexCount
	end
	State.MaxStageCpuTime = os.clock() - StageStart
	State.LastStagedTriangleCount = UntexCount + TexCount
	return UntexCount, TexCount
end

return Geometry
