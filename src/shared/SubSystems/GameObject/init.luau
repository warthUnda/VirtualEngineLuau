--!strict
--!native
--!optimize 2

--[=[
	@class GameObject
	Polymorphic base class for OOP world objects linked through OopLinker.
	Provides shared spatial state (Position, Size, Direction), visibility/tint,
	inheritance via GameObject.Extend, and virtual rendering hooks for subclasses.
]=]

export type GameObjectProps = {
	Position: Vector3?,
	Size: Vector3?,
	Direction: Vector3?,
	Color: Color3?,
	Visible: boolean?,
	EntityId: number?,
	OopId: number?,
}

export type GameObject = {
	ClassName: string,
	__super: any?,
	Position: Vector3,
	Size: Vector3,
	Direction: Vector3,
	Color: Color3,
	Visible: boolean,
	EntityId: number?,
	OopId: number?,
	IsA: (self: GameObject, TargetClassName: string) -> boolean,
	GetPosition: (self: GameObject) -> Vector3,
	SetPosition: (self: GameObject, NewPosition: Vector3) -> (),
	GetSize: (self: GameObject) -> Vector3,
	SetSize: (self: GameObject, NewSize: Vector3) -> (),
	GetDirection: (self: GameObject) -> Vector3,
	SetDirection: (self: GameObject, NewDirection: Vector3) -> (),
	GetTextureId: (self: GameObject) -> number,
	GetTextureBuffer: (self: GameObject) -> buffer?,
	IsRenderable: (self: GameObject) -> boolean,
	Update: (self: GameObject, Dt: number) -> (),
	Destroy: (self: GameObject) -> (),
}

local GameObject = {}
GameObject.__index = GameObject
GameObject.ClassName = "GameObject"
GameObject.__super = nil :: any?

--[=[
	Creates a new polymorphic subclass table inheriting from this class.
	@param SubClassName string -- ClassName assigned to the derived class.
	@return table -- Derived class table with metatable inheritance wired up.
]=]
function GameObject.Extend(BaseClass: any, SubClassName: string): any
	local SubClass = {}
	SubClass.__index = SubClass
	SubClass.ClassName = SubClassName
	SubClass.__super = BaseClass
	setmetatable(SubClass, { __index = BaseClass })
	return SubClass
end

--[=[
	Constructs a base GameObject instance.
	@param Props GameObjectProps? -- Optional initial transform and display properties.
	@return GameObject
]=]
function GameObject.new(Props: GameObjectProps?): GameObject
	local Options = Props or ({} :: GameObjectProps)
	local RawDir = Options.Direction or Vector3.new(0, 0, -1)
	local NormalizedDir = if RawDir.Magnitude > 1e-4 then RawDir.Unit else Vector3.new(0, 0, -1)

	local self = setmetatable({
		ClassName = GameObject.ClassName,
		Position = Options.Position or Vector3.zero,
		Size = Options.Size or Vector3.new(4, 4, 1),
		Direction = NormalizedDir,
		Color = Options.Color or Color3.new(1, 1, 1),
		Visible = if Options.Visible ~= nil then Options.Visible else true,
		EntityId = Options.EntityId,
		OopId = Options.OopId,
	}, GameObject)

	return (self :: any) :: GameObject
end

--[=[
	Checks whether this object is an instance of TargetClassName anywhere in its inheritance chain.
	@param TargetClassName string -- Class name to test against.
	@return boolean
]=]
function GameObject:IsA(TargetClassName: string): boolean
	if self.ClassName == TargetClassName then
		return true
	end

	local Cursor = getmetatable(self)
	while type(Cursor) == "table" do
		if Cursor.ClassName == TargetClassName then
			return true
		end
		Cursor = Cursor.__super
	end

	return false
end

function GameObject:GetPosition(): Vector3
	return self.Position
end

function GameObject:SetPosition(NewPosition: Vector3)
	self.Position = NewPosition
end

function GameObject:GetSize(): Vector3
	return self.Size
end

function GameObject:SetSize(NewSize: Vector3)
	self.Size = NewSize
end

function GameObject:GetDirection(): Vector3
	return self.Direction
end

function GameObject:SetDirection(NewDirection: Vector3)
	if NewDirection.Magnitude > 1e-4 then
		self.Direction = NewDirection.Unit
	end
end

-- Virtual hook: subclasses backed by TextureTable override this to return their TextureId.
function GameObject:GetTextureId(): number
	return 0
end

-- Virtual hook: subclasses backed by TextureTable override this to return their decoded RGBA buffer.
function GameObject:GetTextureBuffer(): buffer?
	return nil
end

-- Virtual hook: returns true when this GameObject should be drawn by QuadRenderer.
function GameObject:IsRenderable(): boolean
	return false
end

-- Virtual per-frame update hook for derived GameObjects.
function GameObject:Update(_Dt: number)
end

function GameObject:Destroy()
	self.Visible = false
	self.EntityId = nil
	self.OopId = nil
end

return GameObject
