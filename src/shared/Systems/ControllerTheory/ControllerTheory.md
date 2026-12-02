# ControllerTheory System

## Classification & Domain Terminology
- **Domain:** Closed-Loop Adaptive Frame-Budget Control (`VirtualEngine` Client Pipeline)
- **Subsystem:** `Shared.Systems.ControllerTheory` & `SharedGameplay.Systems.ControllerTheory`
- **Architecture:** PD + Ceiling-Probe Channel Allocator with Pluggable Subsystem Representatives
- **Memory Model:** Zero-allocation scalar `ChannelState` tables & pre-packed `CameraFrame` binary buffers

## Architectural Mechanisms

- **`Core/ControllerTheoryMath.luau`**: Pure PD + ceiling-probe budget allocator (`ComputeUsableFrameTime`, `ComputeBudgetAllocation`, `StepChannel`) computing `UsableFrameTime = TargetFrameTime - Headroom` (minus `OtherSystemsTime`) with asymmetric drop/rise gains, deadbands, and unit-cost ceiling unlocking.
- **`Controller/ResourceController.luau`**: Singleton controller distributing usable frame budget (`TargetFrameTime - Headroom - OtherSystemsTime`, defaulting to `40 FPS` / `25 ms` target minus `2 ms` headroom) across two `VirtualEngine` channels with mutual slack sharing, actively boosting load up to the equilibrium budget limit (`0.96`) whenever headroom is available:
  - `Renderer` (`0.85` default weight)
  - `Atmosphere` (`0.15` default weight)
- **`Render/RenderingRep.luau`**: Translates `Renderer` score `1..100` to area-proportional linear resolution scale (`GetResolutionScale`, `Interpret`, up to `960x720`) integrated with `Renderer`'s `MatchViewportAspect` and upscale hysteresis, an optional toggleable `WorkerEntities` budget (`SetWorkerEntitiesEnabled`, `InterpretWorkerEntities`, `ApplyWorkerEntitiesBudget`) scaling per-worker front-to-back entity cap (`96..1024`, unlimited at `100`), sub-pixel projection cull (`SubPixelCull`), and item-organization far clip (`120..320`), plus pre-parallel scanline/chunk organization and adaptive worker balance helpers (`OrganizeForParallelism`, `UpdateParallelBalance`, `UpdateStageBalance`).
- **`ControllerReps/AtmosphereShadowRep.luau`**: Translates `Atmosphere` score `1..100` to `Shadows` recompute/caster-rebuild intervals (`4..96` per frame, `1..12` interval) and `SkyOcclusion` sun-disc ray counts (`1`, `9`, or `17`).
- **`Configs/ControllerTheoryConfig.luau` & `sharedGameplay/Systems/ControllerTheory.luau`**: Exposes tunable `ControllerTargetFPS` (`40`), `ControllerTargetFrameTime` (`1 / 40`), `ControllerHeadroomMs` (`2`, aliased as `ControllerFreeTimeReserve`), resolution, worker-entity, and shadow-recompute parameters and a gameplay-facing facade (`Apply()`, `BeginFrame()`, `EndFrame()`, `SetTargetFps()`, `SetTargetFrameTime()`, `SetHeadroomMs()`, `GetUsableFrameTime()`, and channel budget/feedback proxies).
