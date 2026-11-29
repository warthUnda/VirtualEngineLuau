# VirtualEngine Security & Trust-Boundary Audit (`HUMAN_REVIEW_BOARD.md`)

## Verified Server Trust Boundaries

| Boundary | Module | Protections Enforced |
| :--- | :--- | :--- |
| **Envelope & Rate Limiting** | [`InputValidator.luau`](file:///C:/Users/Startklar/Documents/Development/Other/VirtualEngine/src/server/InputValidator.luau) | Per-player token-bucket rate limiters (`Attack`, `RequestHealth`, `ObserverState`, `PlayerState`, `ReadySync`, `TextureSync`, `PlayerRegistry`), strict `typeof(Payload) == "buffer"` + exact byte-length validation (`ValidateBufferEnvelope`), and strike-based kick escalation. |
| **Observer Frustum Packet (`56B`)** | [`ViewObserverCodec.luau`](file:///C:/Users/Startklar/Documents/Development/Other/VirtualEngine/src/shared/Systems/Render/Core/ViewObserverCodec.luau) | Rejects `NaN`, `Inf`, coordinates `>= 1e6`, non-unit basis vectors (`< 0.8` or `> 1.2` squared length), and collinear `Look`/`Up` axes; Gram-Schmidt orthonormalizes `[Right, Up, Look]` and clamps `ExtraBackPadding` (`0..200`) and `FOV` (`10..120`). |
| **Player State Packet (`20B`)** | [`PlayerServiceHelper.luau`](file:///C:/Users/Startklar/Documents/Development/Other/VirtualEngine/src/shared/SubSystems/Player/PlayerService/PlayerServiceHelper.luau) | Verifies exact `20`-byte envelope, finite floats within `[-1e5, 1e5]`, horizontal look bounds, and `InputValidator.ValidateEntityOwnership` so a client can only update its own `PlayerRecord`. |
| **Client Delta Decoder** | [`ReplicationCodec.luau`](file:///C:/Users/Startklar/Documents/Development/Other/VirtualEngine/src/shared/Systems/Replication/ReplicationCodec.luau) | Validates header length (`>= 8B`), upper-bounds `UpdatedCount * 3 + 8 <= PayloadLen`, checks per-mask record byte bounds before every read, and clamps `ServerId` to `[1, MaxEntities]`. |
| **Combat Raycast Authority** | [`DamageService.luau`](file:///C:/Users/Startklar/Documents/Development/Other/VirtualEngine/src/serverGameplay/Combat/DamageService.luau) | Preserved server-side attack rate limiting, finite unit-direction validation via `InputValidator.GetValidDirection`, server-computed ray origin, and server range limits. |
