--!strict
--!native
--!optimize 2

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

-- Libraries --
const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
const EcsTypes = require(SharedFolder:WaitForChild("Types"):WaitForChild("EcsTypes"))
const SettingsComponent = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Ecs"))
const ComponentLibrary = require(SharedFolder:WaitForChild("Systems"):WaitForChild("Ecs"):WaitForChild("ComponentLibrary"))

-- Tables --
local TestHelper = {}

-- Functions --

--[=[
	Creates an isolated `EcsStorageTable` for unit tests.

	@param Capacity number? -- Optional capacity override (default 64).
	@return EcsTypes.EcsStorageTable -- Isolated test ECS storage.
]=]
function TestHelper.CreateTestStorage(Capacity: number?): EcsTypes.EcsStorageTable
	return SettingsComponent.CreateStorage(Capacity or 64)
end

--[=[
	Spawns a test entity into `Storage` using `[RightVector, UpVector, LookVector]` basis conventions.

	@param Storage EcsTypes.EcsStorageTable -- Target isolated storage.
	@param EntityCFrame CFrame -- World transform.
	@param Size Vector3 -- Full extents.
	@param ShapeId number? -- Optional shape ID (`0` = Cube default).
	@param Color Color3? -- Optional color (`White` default).
	@param TextureId number? -- Optional texture ID (`0` default).
	@return number -- Allocated 1-based `EntityId`.
]=]
function TestHelper.SpawnEntity(
	Storage: EcsTypes.EcsStorageTable,
	EntityCFrame: CFrame,
	Size: Vector3,
	ShapeId: number?,
	Color: Color3?,
	TextureId: number?
): number
	const Id = SettingsComponent.AllocateEntity(Storage)
	const ResolvedColor = Color or Color3.new(1, 1, 1)

	ComponentLibrary.SetShapeId(ShapeId or 0, Id, Storage)
	ComponentLibrary.SetTextureId(TextureId or 0, Id, Storage)
	ComponentLibrary.AddPositionComponent(EntityCFrame.Position, Id, Storage)
	ComponentLibrary.AddDirectionComponent(
		EntityCFrame.RightVector,
		EntityCFrame.UpVector,
		EntityCFrame.LookVector,
		Id,
		Storage
	)
	ComponentLibrary.AddSizeComponent(Size, Id, Storage)
	ComponentLibrary.AddVisualComponent(
		math.round(ResolvedColor.R * 255),
		math.round(ResolvedColor.G * 255),
		math.round(ResolvedColor.B * 255),
		Id,
		Storage,
		255
	)

	return Id
end

return TestHelper
