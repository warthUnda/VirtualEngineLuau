--!strict
--!native
--!optimize 2

--[=[
	@class SkyOcclusion
	Sun-disc raycast occlusion against `EntityBvh` with adaptive sample count
	(`1`, `5`, or `9` rays) controlled by `AtmosphereShadowRep`.
]=]

const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const RenderConfig = require(SharedFolder:WaitForChild("Configs"):WaitForChild("RenderConfig"))
const EntityBvh = require(
	SharedFolder:WaitForChild("Systems"):WaitForChild("Render"):WaitForChild("Core"):WaitForChild("EntityBvh")
)
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const CameraStore = require(
	SharedFolder:WaitForChild("SubSystems"):WaitForChild("Camera"):WaitForChild("CameraStore")
)

const NEAR_CLIP = RenderConfig.RenderNearClip :: number
const FAR_CLIP = RenderConfig.RenderFarClip :: number

export type Storage = EcsTypes.EcsStorageTable

export type RendererLike = {
	CullBvh: EntityBvh.EntityBvh?,
	CurrentFrame: number,
}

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

local ActiveSampleCount = #Offsets :: number
local CurrentTree: EntityBvh.EntityBvh? = nil
local CurrentStorage: Storage? = nil
local LastRendererFrame = -1 :: number
local OwnTree: EntityBvh.EntityBvh? = nil

local SkyOcclusion = {}

function SkyOcclusion.SetSampleCount(Count: number)
	ActiveSampleCount = math.clamp(math.floor(Count), 1, #Offsets)
end

function SkyOcclusion.GetSampleCount(): number
	return ActiveSampleCount
end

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

	local Own = OwnTree
	if Own == nil then
		Own = EntityBvh.new(math.max(EntityCount, 16))
		OwnTree = Own
	end
	EntityBvh.Update(Own :: EntityBvh.EntityBvh, Storage, EntityCount)
	CurrentTree = Own
end

function SkyOcclusion.GetClearFraction(Direction: Vector3, AngularRadius: number): number
	const Tree = CurrentTree
	const Storage = CurrentStorage
	if Tree == nil or Storage == nil then
		return 1
	end

	const Dir = vector.create(Direction.X, Direction.Y, Direction.Z)
	const Helper = if math.abs(Dir.y) < 0.99 then vector.create(0, 1, 0) else vector.create(1, 0, 0)
	const AxisA = vector.normalize(vector.cross(Dir, Helper))
	const AxisB = vector.cross(Dir, AxisA)
	const Spread = math.tan(AngularRadius)

	const CamPos = CameraStore.GetCameraTable().CameraCFrame.Position
	const Origin = vector.create(CamPos.X, CamPos.Y, CamPos.Z)

	const Samples = math.clamp(ActiveSampleCount, 1, #Offsets) :: number
	local Clear = 0 :: number
	for I = 1, Samples do
		const Offset = Offsets[I]
		const Sample = vector.normalize(Dir + AxisA * (Spread * Offset.X) + AxisB * (Spread * Offset.Y))
		if EntityBvh.Raycast(Tree, Storage, Origin, Sample, FAR_CLIP, NEAR_CLIP) == nil then
			Clear += 1
		end
	end
	return Clear / Samples
end

return SkyOcclusion
