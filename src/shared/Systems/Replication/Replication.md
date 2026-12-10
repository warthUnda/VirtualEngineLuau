# Replication System (`src/shared/Systems/Replication/`, `src/server/Replication/`, `src/client/Replication/`)

## Architecture (Zero `EventBus`)

- **Dual-Mode Toggle (`EcsConfigs.ReplicationEnabled`)**:
  - `false` (default): Standalone client `Workspace` ingestion (`EcsStorage.PopulateStorageFromWorkspace`).
  - `true`: Server-authoritative ECS world (`ServerEcsStorage`) streamed to clients via `src/server/Replication/init.luau` (`Replicator.Start`), `ReplicationReceiver`, and `ReplicationSender` over pre-created `ReplicatedStorage.CoreEvents` remotes (defined in `default.project.json`).
  - In both modes, ECS entities are untied from `Workspace` part movement/deletion after ingestion, and `WorkspaceCleanup` destroys non-essential `Workspace` children (`BasePart`, `Model`, `Folder`, etc.) after `EcsConfigs.WorkspaceCleanupDelay` (`5s`).
- **Binary Delta Wire Format (`ReplicationCodec.luau`)**:
  - `8B` packet header: `UpdatedCount (u16)`, `ServerEntityCount (u16)`, `ReplicationTick (u32)`.
  - Per-record `3B` prefix: `ServerEntityId (u16)`, `Mask (u8)`.
  - `Mask` bits: `0x01` Position (`12B`), `0x02` Size (`12B`), `0x04` Basis (`24B` `[Right, Up]`), `0x08` Visual (`4B`), `0x10` Settings (`4B`), `0x20` Basis handedness sign (`Look = ±(Right × Up)`), `0x80` Despawn (`0B`).
- **Observer & Player Registry Sync (`ViewObserverCodec.luau`, `ClientObserverSync.luau`, `PlayerClientSync.luau`, `PlayerCuller.luau`)**:
  - `ClientObserverSync` (`src/client/Replication/`) packs throttled `56B` camera observer packets using stateless `ViewObserverCodec` (`src/shared/Systems/Render/Culling/`) over pre-created `CoreEvents.ObserverStateEvent`; the server orthonormalizes axes via `InputValidator` + `ViewObserverCodec` and culls per player in `PlayerCuller`.
  - `PlayerClientSync` (`src/client/Replication/`) reconciles `PlayerRegistryEvent` entries and first/third-person local player ECS visibility on the client, keeping `Shared.SubSystems.Player.PlayerService` free of `LocalPlayer` state.
