--!strict

local BvhConfigs = {}

-- Maximum number of triangles stored in a BVH leaf node before splitting.
BvhConfigs.MaxTrisPerLeaf = 4

-- Numerical tolerance used for ray-triangle determinant and near-hit checks.
BvhConfigs.Epsilon = 1e-6

-- Default maximum raycast distance when no maxDistance argument is provided.
BvhConfigs.DefaultMaxDistance = math.huge

return BvhConfigs
