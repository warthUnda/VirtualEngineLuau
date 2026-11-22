--!native
--!optimize 2

local DrawModule = {}

local Lighting = game:GetService("Lighting")

local EcsConfigs = require(game.ReplicatedStorage.Shared.Configs.EcsConfigs)
local RendererConfigs = require(game.ReplicatedStorage.Shared.Configs.RendererConfigs)
local EcsTypes = require(game.ReplicatedStorage.Shared.Types.EcsTypes)
local SettingsComponent = require(game.ReplicatedStorage.Shared.Systems.Ecs.SettingsComponent)

local WIDTH = RendererConfigs.Width
local HEIGHT = RendererConfigs.Height

local ShadowsEnabled = RendererConfigs.ShadowsEnabled
local ShadowBrightness = RendererConfigs.ShadowBrightness
local ShadowBias = RendererConfigs.ShadowBias
local MinLightHeight = RendererConfigs.MinLightHeight
local FallbackLightDirection = RendererConfigs.FallbackLightDirection.Unit

local MaxEntities = EcsConfigs.MaxEntities
local SettingsStride = EcsConfigs.SettingsStride
local PositionStride = EcsConfigs.PositionStride
local SizeStride = EcsConfigs.SizeStride
local VisualStride = EcsConfigs.VisualStride

-- bit 0 (alive) + bit 1 (should render), both have to be set to draw
-- only these two bits get checked so the oop id can't make a dead slot draw
local RenderMask = SettingsComponent.RenderMask

-- active entities, reused every frame so we don't allocate
-- each entity only gets read from the buffers once per frame instead of once per pixel
local Centers: { Vector3 } = table.create(MaxEntities)
local HalfSizes: { Vector3 } = table.create(MaxEntities)
local ColorsR: { number } = table.create(MaxEntities)
local ColorsG: { number } = table.create(MaxEntities)
local ColorsB: { number } = table.create(MaxEntities)

local function RayIntersectsAABB(
	Origin: Vector3,
	InvDir: Vector3,
	Center: Vector3,
	HalfSize: Vector3
): number?
	local MinBound = Center - HalfSize
	local MaxBound = Center + HalfSize

	local tx1 = (MinBound.X - Origin.X) * InvDir.X
	local tx2 = (MaxBound.X - Origin.X) * InvDir.X
	local tmin = math.min(tx1, tx2)
	local tmax = math.max(tx1, tx2)

	local ty1 = (MinBound.Y - Origin.Y) * InvDir.Y
	local ty2 = (MaxBound.Y - Origin.Y) * InvDir.Y
	tmin = math.max(tmin, math.min(ty1, ty2))
	tmax = math.min(tmax, math.max(ty1, ty2))

	local tz1 = (MinBound.Z - Origin.Z) * InvDir.Z
	local tz2 = (MaxBound.Z - Origin.Z) * InvDir.Z
	tmin = math.max(tmin, math.min(tz1, tz2))
	tmax = math.min(tmax, math.max(tz1, tz2))

	if tmax >= math.max(0, tmin) then
		return if tmin >= 0 then tmin else tmax
	end

	return nil
end

-- stops divide by zero when a direction component is exactly 0
local function SafeInverse(Value: number): number
	if math.abs(Value) < 1e-6 then
		Value = if Value < 0 then -1e-6 else 1e-6
	end
	return 1 / Value
end

-- direction toward the light, uses the sun from Lighting
-- falls back to a fixed one at night or when the sun is too low (long messy shadows)
local function GetLightDirection(): Vector3
	local Direction = Lighting:GetSunDirection()
	if Direction.Y < MinLightHeight then
		Direction = FallbackLightDirection
	end
	return Direction
end

-- true if anything except SkipIndex is between Point and the light
local function IsInShadow(Point: Vector3, LightInvDir: Vector3, SkipIndex: number, Count: number): boolean
	for Index = 1, Count do
		-- a box can't shadow itself
		if Index ~= SkipIndex and RayIntersectsAABB(Point, LightInvDir, Centers[Index], HalfSizes[Index]) then
			return true
		end
	end

	return false
end

function DrawModule.DrawScene(
	EcsStorage: EcsTypes.EcsStorageTable,
	CameraCFrame: CFrame?,
	Fov: number?,
	TargetBuffer: buffer?
): buffer
	local PixelBuffer = TargetBuffer or buffer.create(WIDTH * HEIGHT * 4)

	local CamCFrame = CameraCFrame or workspace.CurrentCamera.CFrame
	local CamFov = math.rad(Fov or workspace.CurrentCamera.FieldOfView)
	local HalfHeight = math.tan(CamFov * 0.5)
	local HalfWidth = HalfHeight * (WIDTH / HEIGHT)

	local Origin = CamCFrame.Position
	local Right = CamCFrame.RightVector
	local Up = CamCFrame.UpVector
	local Look = CamCFrame.LookVector

	local SettingsBuffer = EcsStorage.Settings
	local PositionBuffer = EcsStorage.Position
	local SizeBuffer = EcsStorage.Size
	local VisualBuffer = EcsStorage.Visual

	-- collect the active entities once per frame
	local Count = 0
	for Id = 1, MaxEntities do
		local Settings = buffer.readu32(SettingsBuffer, (Id - 1) * SettingsStride)

		-- skip if it's not alive AND should render
		if bit32.band(Settings, RenderMask) ~= RenderMask then
			continue
		end

		local SizeOffset = (Id - 1) * SizeStride
		local HalfSize = Vector3.new(
			buffer.readf32(SizeBuffer, SizeOffset),
			buffer.readf32(SizeBuffer, SizeOffset + 4),
			buffer.readf32(SizeBuffer, SizeOffset + 8)
		) * 0.5

		-- zero sized stuff shouldn't draw or cast shadows
		if HalfSize.X <= 0 or HalfSize.Y <= 0 or HalfSize.Z <= 0 then
			continue
		end

		local PosOffset = (Id - 1) * PositionStride
		local VisualOffset = (Id - 1) * VisualStride

		Count += 1
		Centers[Count] = Vector3.new(
			buffer.readf32(PositionBuffer, PosOffset),
			buffer.readf32(PositionBuffer, PosOffset + 4),
			buffer.readf32(PositionBuffer, PosOffset + 8)
		)
		HalfSizes[Count] = HalfSize
		ColorsR[Count] = buffer.readu8(VisualBuffer, VisualOffset)
		ColorsG[Count] = buffer.readu8(VisualBuffer, VisualOffset + 1)
		ColorsB[Count] = buffer.readu8(VisualBuffer, VisualOffset + 2)
	end

	local LightDir = GetLightDirection()
	local LightInvDir = Vector3.new(SafeInverse(LightDir.X), SafeInverse(LightDir.Y), SafeInverse(LightDir.Z))

	for y = 0, HEIGHT - 1 do
		local v = 1 - ((y + 0.5) / HEIGHT) * 2

		for x = 0, WIDTH - 1 do
			local u = ((x + 0.5) / WIDTH) * 2 - 1
			local RayDir = (Look + Right * (u * HalfWidth) + Up * (v * HalfHeight)).Unit
			local InvDir = Vector3.new(1 / RayDir.X, 1 / RayDir.Y, 1 / RayDir.Z)

			local ClosestT = math.huge
			local ClosestIndex = 0
			local R, G, B = 135, 206, 235 -- sky

			for Index = 1, Count do
				local HitT = RayIntersectsAABB(Origin, InvDir, Centers[Index], HalfSizes[Index])
				if HitT and HitT < ClosestT then
					ClosestT = HitT
					ClosestIndex = Index
				end
			end

			if ClosestIndex > 0 then
				R = ColorsR[ClosestIndex]
				G = ColorsG[ClosestIndex]
				B = ColorsB[ClosestIndex]

				if ShadowsEnabled then
					-- shadow ray from the hit point toward the light, darken if something blocks it
					local HitPoint = Origin + RayDir * ClosestT + LightDir * ShadowBias
					if IsInShadow(HitPoint, LightInvDir, ClosestIndex, Count) then
						R = math.floor(R * ShadowBrightness)
						G = math.floor(G * ShadowBrightness)
						B = math.floor(B * ShadowBrightness)
					end
				end
			end

			local PixelOffset = (y * WIDTH + x) * 4
			buffer.writeu8(PixelBuffer, PixelOffset, R)
			buffer.writeu8(PixelBuffer, PixelOffset + 1, G)
			buffer.writeu8(PixelBuffer, PixelOffset + 2, B)
			buffer.writeu8(PixelBuffer, PixelOffset + 3, 255)
		end
	end

	return PixelBuffer
end

return DrawModule