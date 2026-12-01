--!strict
--!native
--!optimize 2

-- Configs --
export type EcsStorageTable = {
	Settings: buffer,
	Position: buffer,
	Orientation: buffer,
	Direction: buffer,
	Size: buffer,
	Visual: buffer,
	ActiveFlags: buffer?,
	DirtyFlags: buffer?,
	VersionBuffer: buffer?,
	FreeSlots: buffer?,
	FreeCount: number?,
	EntityCount: number?,
	ActiveEntityCount: number?,
	MutationRevision: number?,
	OopLinker: any?,
}

-- Tables --
local EcsTypes = {}

return EcsTypes
