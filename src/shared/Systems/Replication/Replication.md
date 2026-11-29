# Replication System (`src/shared/Systems/Replication/`, `src/server/Replication/`, `src/client/Replication/`)

## Architecture (Zero `EventBus`)

- **Dual-Mode Toggle (`EcsConfigs.ReplicationEnabled`)**:
  - `false` (default): Standalone client `Workspace` ingestion (`EcsStorage.PopulateStorageFromWorkspace`).
  - `true`: Server-authoritative ECS world (`ServerEcsStorage`) streamed to clients via `Replicator`, `ReplicationReceiver`, and `ReplicationSender`.
- **Binary Delta Wire Format (`ReplicationCodec.luau`)**:
  - `8B` packet header: `UpdatedCount (u16)`, `ServerEntityCount (u16)`, `ReplicationTick (u32)`.
  - Per-record `3B` prefix: `ServerEntityId (u16)`, `Mask (u8)`.
  - `Mask` bits: `0x01` Position (`12B`), `0x02` Size (`12B`), `0x04` Basis (`24B` `[Right, Up]`), `0x08` Visual (`4B`), `0x10` Settings (`4B`), `0x20` Basis handedness sign (`Look = ±(Right × Up)`), `0x80` Despawn (`0B`).
- **Observer Culling (`ViewObserverCodec.luau`, `PlayerCuller.luau`)**:
  - Clients transmit throttled `56B` camera observer packets over an `UnreliableRemoteEvent`; server orthonormalizes axes via `InputValidator` + `ViewObserverCodec` and culls out-of-frustum / occluded dynamic entities per player.
