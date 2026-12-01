--!strict
--!native
--!optimize 2

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Imports --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const RenderRoot = SharedFolder:WaitForChild("Systems"):WaitForChild("Render")
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const RenderEntityStageHelper = require(script:WaitForChild("RenderStage"):WaitForChild("RenderEntityStageHelper"))
const RenderWorkerGateway = require(RenderRoot:WaitForChild("Rasterizer"):WaitForChild("RenderWorkerGateway"))
const Shadows = require(RenderRoot:WaitForChild("Shadows"))

-- Variables --
local Geometry = {
	StageEntitiesDual = RenderEntityStageHelper.StageEntitiesDual,
	StageIndexedEntities = RenderEntityStageHelper.StageIndexedEntities,
}

-- Functions --

--[=[
	Stages visible entities (indexed or linear) and contact shadows on the calling thread.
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
	local UntexCount, TexCount = 0, 0
	if PackedCount > 0 then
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
	else
		State.StageOutput.UntexCount, State.StageOutput.TexCount = 0, 0
	end
	State.MaxStageCpuTime = os.clock() - StageStart
	State.LastStagedTriangleCount = UntexCount + TexCount
	return UntexCount, TexCount
end

--[=[
	Partitions and dispatches front-to-back entity chunks across parallel `Actor` workers.
]=]
function Geometry.DispatchParallelStage(
	State: any,
	StageStorage: EcsTypes.EcsStorageTable,
	PackedCount: number,
	FrameId: number
): number
	if State.UseIndexedStage and State.SortedIds ~= nil then
		return RenderWorkerGateway.DispatchStageChunks(
			State.WorkerActors,
			StageStorage,
			PackedCount,
			State.CameraFrame,
			FrameId,
			State.SortedIds,
			State.SubScratch,
			State.WorkerStageWeights
		)
	end
	return RenderWorkerGateway.DispatchStageChunks(
		State.WorkerActors,
		StageStorage,
		PackedCount,
		State.CameraFrame,
		FrameId,
		nil,
		nil,
		State.WorkerStageWeights
	)
end

return Geometry
