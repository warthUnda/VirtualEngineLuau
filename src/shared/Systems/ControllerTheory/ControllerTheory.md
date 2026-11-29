# ControllerTheory System

Closed-loop adaptive frame-budget controller tailored to `VirtualEngine`'s client pipeline.

## Architecture

- **`Core/ControllerTheoryMath.luau`**: Pure PD + ceiling-probe budget allocator (`ComputeBudgetAllocation`, `StepChannel`) with asymmetric drop/rise gains, deadbands, and unit-cost ceiling unlocking.
- **`Controller/ResourceController.luau`**: Singleton controller distributing usable frame budget (`TargetFrameTime - FreeTimeReserve`) across two `VirtualEngine` channels with mutual slack sharing:
  - `Renderer` (`0.85` default weight)
  - `Atmosphere` (`0.15` default weight)
- **`ControllerReps/RenderingRep.luau`**: Translates `Renderer` score `1..100` to area-proportional linear resolution scale (`GetResolutionScale`, `Interpret`) integrated with `Renderer`'s `MatchViewportAspect` and upscale hysteresis.
- **`ControllerReps/AtmosphereShadowRep.luau`**: Translates `Atmosphere` score `1..100` to `Shadows` recompute/caster-rebuild intervals (`2..24` per frame, `8..24` interval) and `SkyOcclusion` sun-disc ray counts (`1`, `5`, or `9`).
