--!strict

-- SkyOcclusion
-- answers one question: "can the camera actually see this spot in the sky?"
-- Sun.Step feeds it the renderer once per frame (it already runs every frame), and then
-- Sun and NightSky just ask it about their own directions.
-- ModuleScript, goes in the same folder as Sun (StarterPlayerScripts.Client)

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage")

-- Libraries --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const RenderConfig = require(SharedFolder:WaitForChild("Configs"):WaitForChild("RenderConfig"))
const EntityBvh = require(
	SharedFolder:WaitForChild("Systems"):WaitForChild("Render"):WaitForChild("Core"):WaitForChild("EntityBvh")
)
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const CameraStore = require(
	SharedFolder:WaitForChild("SubSystems"):WaitForChild("Camera"):WaitForChild("CameraStore")
)

-- Configs --
const NEAR_CLIP = RenderConfig.RenderNearClip :: number
const FAR_CLIP = RenderConfig.RenderFarClip :: number

export type Storage = EcsTypes.EcsStorageTable

-- the only bits of the renderer we read, a full RenderObject fits
export type RendererLike = {
	CullBvh: EntityBvh.EntityBvh?,
	CurrentFrame: number,
}

-- 9 sample spots over a disc: the centre, 4 at half radius, 4 at 90% (turned 45 degrees).
-- these are unit offsets, they get scaled by the size of whatever we're checking.
const Offsets: { { X: number, Y: number } } = {}
local function addOffset(Radius: number, Angle: number)
	table.insert(Offsets, { X = Radius * math.cos(Angle), Y = Radius * math.sin(Angle) })
end
addOffset(0, 0)
for I = 0, 3 do
	addOffset(0.5, I * math.pi / 2)
end
for I = 0, 3 do
	addOffset(0.9, I * math.pi / 2 + math.pi / 4)
end

-- Variables --
local CurrentTree: EntityBvh.EntityBvh? = nil
local CurrentStorage: Storage? = nil
local LastRendererFrame = -1
local OwnTree: EntityBvh.EntityBvh? = nil -- only used when the renderer has no tree of its own

local SkyOcclusion = {}

-- Functions --

--[=[
	Call once per frame AFTER Renderer:DrawFrame so the tree matches what's on screen.
	The renderer refits its tree every DrawFrame, so moving stuff is already covered.
	If it skipped a frame (the last one was still running) we refit it ourselves.
]=]
function SkyOcclusion.Update(RendererInstance: RendererLike, Storage: Storage, EntityCount: number)
	CurrentStorage = Storage

	const RenderedFrame = RendererInstance.CurrentFrame
	const RendererAdvanced = RenderedFrame ~= LastRendererFrame
	LastRendererFrame = RenderedFrame

	const Tree = RendererInstance.CullBvh
	if Tree ~= nil then
		if not RendererAdvanced then
			EntityBvh.Update(Tree, Storage, EntityCount)
		end
		CurrentTree = Tree
		return
	end

	-- culling is off or nothing was in the scene yet, keep our own tree
	local Own = OwnTree
	if Own == nil then
		Own = EntityBvh.new(math.max(EntityCount, 16))
		OwnTree = Own
	end
	EntityBvh.Update(Own :: EntityBvh.EntityBvh, Storage, EntityCount)
	CurrentTree = Own
end

--[=[
	0 to 1, how much of a disc in the sky the camera can see.
	Direction points at the middle of the disc, AngularRadius is in radians.
	1 = nothing in the way, 0 = completely covered.
]=]
function SkyOcclusion.GetClearFraction(Direction: Vector3, AngularRadius: number): number
	const Tree = CurrentTree
	const Storage = CurrentStorage
	if Tree == nil or Storage == nil then
		-- nothing to test against yet, so don't hide anything
		return 1
	end

	const Dir = vector.create(Direction.X, Direction.Y, Direction.Z)
	const Helper = if math.abs(Dir.y) < 0.99 then vector.create(0, 1, 0) else vector.create(1, 0, 0)
	const AxisA = vector.normalize(vector.cross(Dir, Helper))
	const AxisB = vector.cross(Dir, AxisA)
	const Spread = math.tan(AngularRadius)

	-- the rays have to start where the renderer's camera really is. workspace.CurrentCamera can't
	-- be used for this: CameraService only copies the rotation onto it and parks it at a fixed
	-- spot, so rays from there would start in the wrong place and never hit anything.
	const CamPos = CameraStore.GetCameraTable().CameraCFrame.Position
	const Origin = vector.create(CamPos.X, CamPos.Y, CamPos.Z)

	local Clear = 0
	for _, Offset in Offsets do
		const Sample = vector.normalize(Dir + AxisA * (Spread * Offset.X) + AxisB * (Spread * Offset.Y))
		if EntityBvh.Raycast(Tree, Storage, Origin, Sample, FAR_CLIP, NEAR_CLIP) == nil then
			Clear += 1
		end
	end
	return Clear / #Offsets
end

return SkyOcclusion