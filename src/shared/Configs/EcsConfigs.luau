--!strict
--!native
--!optimize 2

-- Tables --
local EcsConfigs = {}

-- Strides & Bitfield Layout --
EcsConfigs.SettingsStride = 4 :: number
EcsConfigs.TextureIdBitOffset = 7 :: number
EcsConfigs.TextureIdBitCount = 8 :: number
EcsConfigs.MaxTextureId = bit32.lshift(1, EcsConfigs.TextureIdBitCount) - 1 :: number

EcsConfigs.OopIdBitCount = 10 :: number
EcsConfigs.OopIdBitOffset = 22 :: number
EcsConfigs.OopListCapacity = bit32.lshift(1, EcsConfigs.OopIdBitCount) :: number
EcsConfigs.MaxOopObjects = EcsConfigs.OopListCapacity - 1 :: number

-- Component Strides (4-byte aligned Visual RGBA) --
EcsConfigs.VisualStride = 4 :: number
EcsConfigs.PositionStride = 12 :: number
EcsConfigs.OrientationStride = 12 :: number
EcsConfigs.DirectionStride = 36 :: number
EcsConfigs.SizeStride = 12 :: number
EcsConfigs.EntityStride = (
	EcsConfigs.SettingsStride
	+ EcsConfigs.VisualStride
	+ EcsConfigs.PositionStride
	+ EcsConfigs.OrientationStride
	+ EcsConfigs.DirectionStride
	+ EcsConfigs.SizeStride
) :: number

-- Capacity & Runtime Toggles --
EcsConfigs.MaxEntities = 2048 :: number
EcsConfigs.PlaneCollectionTag = "Plane" :: string
EcsConfigs.ReplicationEnabled = false :: boolean
EcsConfigs.RunAutomatedTests = true :: boolean

return EcsConfigs
