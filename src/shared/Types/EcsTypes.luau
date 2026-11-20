local EcsTypes = {}

export type EcsStorageTable = {
	Settings: buffer,
	Position: buffer,
	Orientation: buffer,
	Direction: buffer,
	Size: buffer,
	Visual: buffer,
}

return EcsTypes
