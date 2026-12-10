--!strict
--!optimize 2

-- Tables --
local EcsConfigs = {}

-- Strides & Bitfield Layout --
EcsConfigs.SettingsStride = 4 :: number
EcsConfigs.TextureIdBitOffset = 7 :: number
EcsConfigs.TextureIdBitCount = 8 :: number
EcsConfigs.FaceMaskBitOffset = 15 :: number
EcsConfigs.FaceMaskBitCount = 6 :: number
EcsConfigs.CastShadowBit = 21 :: number

EcsConfigs.OopIdBitCount = 10 :: number
EcsConfigs.OopIdBitOffset = 22 :: number

-- Component Strides (4-byte aligned Visual RGBA) --
EcsConfigs.VisualStride = 4 :: number
EcsConfigs.PositionStride = 12 :: number
EcsConfigs.OrientationStride = 12 :: number
EcsConfigs.DirectionStride = 36 :: number
EcsConfigs.SizeStride = 12 :: number

-- Capacity & Runtime Toggles --
EcsConfigs.MaxEntities = 2048 :: number
EcsConfigs.PlaneCollectionTag = "Plane" :: string
EcsConfigs.ReplicationEnabled = false :: boolean
EcsConfigs.RunAutomatedTests = true :: boolean
EcsConfigs.WorkspaceCleanupDelay = 5 :: number

return EcsConfigs
