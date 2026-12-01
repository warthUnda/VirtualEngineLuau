---
name: cleanSystem
description: Explicit slash-command skill (/cleanSystem). Parameterized tactical code-cleanup, dead-code elimination, defensive-bloat removal, and separation-of-concerns organization pipeline for any Luau/Roblox engine system. Accepts `system=<System>` (or `/cleanSystem <System>`) and audits, strips bloat, relocates misplaced logic, and verifies via Studio TestEZ. Never activate passively unless explicitly invoked via /cleanSystem.
---

# Tactical System Cleanup & Organization Pipeline (`/cleanSystem`)

## 1. Strict Invocation & Parameter Parsing

- **EXPLICIT SLASH-COMMAND ONLY:** Do **NOT** activate or run this skill automatically during normal feature work or bug fixing. Activate **only** when the user explicitly invokes `/cleanSystem`.
- **Required Parameter — `system`:**
  - Accept either positional syntax (`/cleanSystem Render`, `/cleanSystem HashGrid,Bvh`) or key-value syntax (`/cleanSystem system=Render`, `/cleanSystem system=Player mode=audit`).
  - Resolve `<system>` to its directory under `src/shared/Systems/<System>`, `src/shared/SubSystems/<System>`, `src/client/<System>`, `src/server/<System>`, or `src/sharedGameplay/`. If omitted, ask the user which system to clean.
- **Optional Parameter — `mode`:**
  - `mode=apply` (default): Audit, execute the tactical cleanup, update `<System>.md`, and verify in Roblox Studio.
  - `mode=audit`: Run the tactical scan and present a categorized findings report with exact file links and line numbers without editing files.

---

## 2. Core Principles of Tactical Organization

Apply established refactoring and modular design principles strictly within the target `system` without changing external runtime behavior:

1. **Domain-Concern Folders Over Technical Grab-Bags (Separation of Concerns):**
   - Group files by *what concern they own* (e.g., `Culling/`, `Geometry/`, `Shadows/`, `Rasterizer/`, `Texture/`), **not** by generic technical catch-alls (`Core/`, `Controller/`, `Helpers/`, `Utils/`).
   - Each concern folder exposes a focused `init.luau` entrypoint so a linear `<System>Flow.luau` connector can orchestrate the pipeline top-to-bottom.
   - Follow the **Rule of Least Surprise**: any function or module must live where a newcomer would immediately expect to find it.
2. **High Cohesion, Low Coupling:**
   - Keep data and the functions that manipulate it together.
   - Break *Inappropriate Intimacy* and cross-concern circular dependencies by moving misplaced functions to the module that owns the data they operate on.
3. **Pure Connectors — No "Hippy Helpers":**
   - Avoid multi-hop wrapper chains (`init` -> `FrameHelper` -> `SyncHelper` -> actual subsystem). Each subsystem exposes its own function directly to the flow connector.
4. **Behavior-Preserving Atomic Steps:**
   - Never mix tactical cleanup with new features or gameplay behavior changes.
   - Preserve all `.agent/skills/code-formatting/SKILL.md` invariants (`--!strict`, `--!native`, `--!optimize 2`, tabs, `<= 250` non-comment lines per file, zero heap allocations on hot loops, no leading `(` statements).

---

## 3. Tactical Audit Checklist (6 Smell Categories)

Scan every `.luau` file inside the target `system` against all six tactical categories:

### 3.1 Dead Code & Orphaned Exports (Dead Code Elimination)
- Run a repo-wide reference-count scan across `src/` for every exported `Module.Func` / `Module:Method` defined in `<system>`.
- Flag and remove:
  - Functions with **0 external callers** (or only called by other dead functions).
  - Entire legacy modules superseded by newer implementations.
  - Write-only state fields (initialized and written, never read).
  - Unused `export type` aliases, dead `require(...)` imports, and unreferenced config constants.
- *Caution:* Verify dynamic/reflection callers (`TestEZ`, `Actor:SendMessage`, `OopList`, `sharedGameplay` facades) before deleting.

### 3.2 Useless Defensive Programming
- Strip redundant guards on internal strictly-typed paths:
  - Dead `Config.Key or <literal>` fallbacks when `Config.Key` is already defined in `*Config.luau`.
  - Hot-path `type(x) ~= ...` / `typeof(x) ~= ...` checks on internal typed objects or buffers.
  - Redundant `or 0` / `or 1` / `~= nil` guards on pre-initialized state fields or guaranteed callback arguments.
  - Unused warn-once flags (`WarnedNo*`) or dead fallback `elseif` branches.
- **Preserve legitimate boundaries:** Keep `typeof`/length validation on untrusted `RemoteEvent` network buffers and `pcall` around volatile Roblox engine APIs (`AssetService`, `DataStoreService`, disconnecting `Player`/destroyed `Instance` guards).

### 3.3 Middle Man, Speculative Generality & Leftover Probes
- **Middle Man:** Inline or remove 1-line pass-through wrappers that add indirection without encapsulating state or policy.
- **Speculative Generality (YAGNI):** Remove unused optional parameters, unused hooks, and abstractions built "just in case."
- **Temporary Telemetry:** Delete leftover benchmark probes (`*PerfProbe.luau`), debug `print` loops, and extra `BindableEvent` / `Actor` telemetry arguments that exist only for profiling.

### 3.4 Feature Envy, Misplaced Logic & Duplication
- **Feature Envy:** Move functions that primarily read/write another module's data or constants into the module that owns that data (*Move Method*).
- **Duplicated Logic:** Consolidate repeated math/validation blocks (e.g., identical bounds checks or transform comparisons across sibling functions) into one shared local or sibling helper.
- **Shotgun Surgery:** Pull scattered fragments of a single concern (e.g., texture version checks split across a gateway and a texture module) back into the owning concern's `init.luau`.
- **Self-Defeating Work:** Flag periodic forced rebuilds/re-queries that invalidate caches or precomputed data unnecessarily.

### 3.5 Redundant Native / Memory Work (Luau-Specific)
- Remove manual zero-fill loops on `buffer.create(N)` (Luau guarantees `buffer.create` is zero-initialized).
- Replace `buffer.copy(Dest, Off, ZeroTemplate, 0, Len)` with direct `buffer.fill(Dest, Off, 0, Len)` and delete unused zero-template buffers.
- Remove unused scratch buffers or redundant buffer copies.

### 3.6 Control-Flow Clarity & File Size
- Flatten nested `if` pyramids (`> 2` levels) into early `return` / `continue` guard clauses.

---

## 4. Mandatory Execution Workflow

### Step 1: Automated Tactical Scan
Run read-only PowerShell scans over `<system>` and `src/`:
1. **Export reference count:** Extract every `function Mod[.:]Name(` in `<system>` and count occurrences across all `.luau` files in `src/`.
2. **Defensive-pattern scan:** Grep `<system>` for `typeof(`, `type(`, `or 0`, `or 1`, `or {}`, `Config.* or `, `pcall(`, `Warned`, and `PerfProbe`.
3. **Line-count & folder audit:** Check non-comment line counts and whether generic `Core/` / `Controller/` folders exist that should be folded into concern folders.

### Step 2: Categorize & Scope
- Group findings into the 6 categories from Section 3.
- If `mode=audit`, present the categorized report with clickable file links and stop.
- If `mode=apply`, commit to a concise `update_steps` checklist and execute atomically.

### Step 3: Atomic Cleanup & Relocation
1. Delete dead modules, unused exports, dead state fields, and leftover telemetry probes.
2. Strip useless defensive checks and dead config fallbacks.
3. Replace redundant zero-fill templates with `buffer.fill(..., 0, ...)`.
4. Move misplaced functions/files into their owning concern folders and update all internal and external `require(...)` paths across `src/`.
5. Update `<System>.md` to reflect the cleaned layout and responsibilities.

### Step 4: Verification (Zero Regressions)
1. **Stale Reference Check:** Grep all of `src/` for every deleted/moved module, function, field, and folder name — must return **0 hits**.
3. **Roblox Studio TestEZ Verification:** Run the game via Roblox Studio MCP (`list_roblox_studios` -> `start_stop_play(is_start=true)` -> `get_console_output` -> `start_stop_play(is_start=false)`) and confirm all relevant server/client TestEZ suites pass with **0 failures** and **0 runtime errors**.
4. Report a concise summary of removed bloat, relocated logic, and Studio test results.
