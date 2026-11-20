local DrawModule = {}

local EcsConfigs = require(game.ReplicatedStorage.Shared.Configs.EcsConfigs)
local RendererConfigs = require(game.ReplicatedStorage.Shared.Configs.RendererConfigs)
local EcsTypes = require(game.ReplicatedStorage.Shared.Types.EcsTypes)

local WIDTH = RendererConfigs.Width
local HEIGHT = RendererConfigs.Height

local MaxEntities = EcsConfigs.MaxEntities
local SettingsStride = EcsConfigs.SettingsStride
local PositionStride = EcsConfigs.PositionStride
local SizeStride = EcsConfigs.SizeStride
local VisualStride = EcsConfigs.VisualStride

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

	for y = 0, HEIGHT - 1 do
		local v = 1 - ((y + 0.5) / HEIGHT) * 2

		for x = 0, WIDTH - 1 do
			local u = ((x + 0.5) / WIDTH) * 2 - 1
			local RayDir = (Look + Right * (u * HalfWidth) + Up * (v * HalfHeight)).Unit
			local InvDir = Vector3.new(1 / RayDir.X, 1 / RayDir.Y, 1 / RayDir.Z)

			local ClosestT = math.huge
			local R, G, B = 135, 206, 235 -- sky background

			for Id = 1, MaxEntities do
				local Settings = buffer.readu32(SettingsBuffer, (Id - 1) * SettingsStride)
				if Settings == 0 then
					continue
				end

				local PosOffset = (Id - 1) * PositionStride
				local Position = Vector3.new(
					buffer.readf32(PositionBuffer, PosOffset),
					buffer.readf32(PositionBuffer, PosOffset + 4),
					buffer.readf32(PositionBuffer, PosOffset + 8)
				)

				local SizeOffset = (Id - 1) * SizeStride
				local HalfSize = Vector3.new(
					buffer.readf32(SizeBuffer, SizeOffset),
					buffer.readf32(SizeBuffer, SizeOffset + 4),
					buffer.readf32(SizeBuffer, SizeOffset + 8)
				) * 0.5

				local HitT = RayIntersectsAABB(Origin, InvDir, Position, HalfSize)
				if HitT and HitT < ClosestT then
					ClosestT = HitT
					local VisualOffset = (Id - 1) * VisualStride
					R = buffer.readu8(VisualBuffer, VisualOffset)
					G = buffer.readu8(VisualBuffer, VisualOffset + 1)
					B = buffer.readu8(VisualBuffer, VisualOffset + 2)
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
