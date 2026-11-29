local EcsConfigs = {}

EcsConfigs.SettingsStride = 4 -- 4 bytes (32-bit bitfield)
EcsConfigs.OopIdBitCount = 10 -- 10 bits inside Settings allocated for OOP object IDs (bits 22..31)
EcsConfigs.OopIdBitOffset = 22
EcsConfigs.OopListCapacity = bit32.lshift(1, EcsConfigs.OopIdBitCount) -- 1024 slots (2^10)
EcsConfigs.MaxOopObjects = EcsConfigs.OopListCapacity - 1 -- 1023 usable IDs (0 = none)

EcsConfigs.VisualStride = 3 -- 3 uint8 = 3 bytes
EcsConfigs.PositionStride = 12
EcsConfigs.OrientationStride = 12
EcsConfigs.DirectionStride = 36 -- 3 vector3
EcsConfigs.SizeStride = 12

EcsConfigs.EntityStride = 56 -- in bits, how big a entity is

-- maximum amount of entities inside of one storage at a time
-- was 50, which silently dropped every part after the 50th (no render, no collision)
-- the hash grid stores ids in 16 bits, so 65535 is the hard ceiling
EcsConfigs.MaxEntities = 2048

return EcsConfigs