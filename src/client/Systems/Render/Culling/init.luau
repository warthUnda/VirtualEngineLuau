--!strict
--!optimize 2

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Imports --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const ConfigsFolder = SharedFolder:WaitForChild("Configs")
const SharedCulling = SharedFolder:WaitForChild("Systems"):WaitForChild("Render"):WaitForChild("Culling")
const RenderConfig = require(ConfigsFolder:WaitForChild("RenderConfig"))
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const EntityBvh = require(SharedCulling:WaitForChild("EntityBvh"))
const ViewCulling = require(SharedCulling:WaitForChild("ViewCulling"))

-- Variables --
local Culling = {
	EntityBvh = EntityBvh,
	ViewCulling = ViewCulling,
}

-- Functions --

--[=[
	Updates the scene BVH, frustum-culls visible entities, and prepares sorted front-to-back indices.

	@param State any -- Mutable renderer instance state.
	@param Storage EcsTypes.EcsStorageTable -- Source ECS storage table.
	@param SceneCount number -- Active entity high-water count.
	@return (EcsTypes.EcsStorageTable, number, number) -- Source storage, expanded visible count, and raw visible count.
]=]
function Culling.Execute(
	State: any,
	Storage: EcsTypes.EcsStorageTable,
	SceneCount: number
): (EcsTypes.EcsStorageTable, number, number)
	if not RenderConfig.UseBvhCulling or SceneCount <= 0 then
		State.UseIndexedStage = false
		return Storage, SceneCount, SceneCount
	end

	local CullBvh = State.CullBvh
	if CullBvh == nil then
		CullBvh = EntityBvh.new(SceneCount)
		State.CullBvh = CullBvh
	end

	EntityBvh.Update(CullBvh, Storage, SceneCount)
	const RawVisibleCount = EntityBvh.Cull(CullBvh, State.CameraFrame) :: number
	const SortedIds, ExpandedCount, SubScratch =
		ViewCulling.PrepareFrontToBack(CullBvh, Storage, RawVisibleCount, State.CameraFrame)
	State.UseIndexedStage = true
	State.SortedIds = SortedIds
	State.SubScratch = SubScratch
	return Storage, ExpandedCount, RawVisibleCount
end

return Culling
