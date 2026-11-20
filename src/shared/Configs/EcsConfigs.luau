local EcsConfigs = {}

EcsConfigs.SettingsStride = 4 -- 4 bytes (32-bit bitfield)
EcsConfigs.VisualStride = 3 -- 3 uint8 = 3 bytes
EcsConfigs.PositionStride = 12
EcsConfigs.OrientationStride = 12
EcsConfigs.DirectionStride = 36 -- 3 vector3
EcsConfigs.SizeStride = 12

EcsConfigs.EntityStride = 56 -- in bits, how big a entity is
EcsConfigs.MaxEntities = 50 -- maximum amount of entities inside of one storage at a time

return EcsConfigs
