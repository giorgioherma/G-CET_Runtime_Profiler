# Project B — first measured native observer dormancy milestone (2026-11-30)

**Status:** game-proven sole-Before OnAction attachment/binding on official CET and the existing pinned profiler; measured elimination of its pre-marshalling workload on the reduced controlled stack. **Not** general observer coverage, full-engine optimization, full real-mod wake parity acceptance or production release. Preserve this known working experimental reference.

## 1. Owner-approved design and history

Lua decides; the existing canonical 0-Engine Scheduler.Demand communicates; G-Engine executes; the profiler measures. No new native gameplay decisions, per-mod adapters, separate scheduler, polling, semantic catalog, or profiler-side optimization execution. Reuse existing Lua dormancy and cadence decisions. The user explicitly rejected the separate profiler implementation and requested continuing the existing implementation.

Project A remains intact: shared pose/orientation/Euler production, stable Blackboard/key definitions, exact ordered reads, fastest active consumer cadence, synchronous and event-driven activation, lifecycle/fallback. Mutable PSM batching remains retired. This milestone adds pre-dispatch elimination rather than merely reducing the Lua callback body.

Before: a dormant Lua observer can return immediately, but CET has already converted argument/receiver objects and allocated LuaJIT temporaries. In the measured baseline PURE OnAction preparation costs exactly 517 positive allocator bytes and three positive allocator requests per prepared call. Earlier exploratory 30112026_011220 (359.913 s, different route, not the matched baseline) recorded 443484 calls / 229281228 bytes / 1330452 operations. Do not extrapolate that to a measured after result.

- #115 experimental native/source bridge and experimental profiler rebuild #113 (run 46331066211) were withdrawn, even though green. CET Resolver rollback [c45037d](https://github.com/giorgioherma/G-CET_Runtime_Profiler/commit/c45037d2fb00d97fb71ace4025ca379d35cbb95d) restored original four profiler build inputs/workflow byte-for-byte from 4403557b. No new ASI needed.
- Native [900c6e6](https://github.com/giorgioherma/G-CET_Runtime_Profiler/commit/900c6e6f962a7eebf02cec77c054580373c6215b) extends one exact-image external adapter to both binaries. #117 GREEN; actual image and matched-PDB evidence #33/#34.
- Existing installed 0-EngineOURpatch.zip wins conflicts against original 0-EngineORIG.zip. Both user supplied; not published here. Existing legacy PlayerAction bridge, native entry hook, Scheduler.Demand.OwnObserver and native APIs already present. No re-generation required for the ABI-compatible native-only test. Console verified all five API functions; no reported PlayerAction subscribers via the registered-mod list (not proof against direct subscriptions); debug.getupvalue unavailable.
- #118 cold trace [11320f5](https://github.com/giorgioherma/G-CET_Runtime_Profiler/commit/11320f5af74a04e49e050ee0b1ae21535d55b528) exposed actual failure: prepare 20364 succeeded, bind 18792 refused because preparation thread was assumed to be callback owner, retirement on 20364.
- #119 [6e8d3a4](https://github.com/giorgioherma/G-CET_Runtime_Profiler/commit/6e8d3a4dbb33335193e6f81d1828caed21124e59) corrects this in existing live sole-Before binding and machine gate, not new architecture. Native-only replacement, unchanged Lua, profiler and GCO.

## 2. Exact known working experimental build

| Item | Verified identity |
| --- | --- |
| Native source branch | dev/native-fixed-cache-player-state |
| Native source commit | 6e8d3a4dbb33335193e6f81d1828caed21124e59 |
| Native CI | [#119 GREEN 2/2](https://github.com/giorgioherma/G-CET_Runtime_Profiler/actions/runs/46338390511) |
| Native Windows job | 141583964472; compiled against pinned RED4ext SDK, actual official and profiler image preflight, typed ABI and quiet hot-path diagnostic contract |
| Payload | [artifact 15340489444](https://github.com/giorgioherma/G-CET_Runtime_Profiler/actions/runs/46338390511/artifacts/15340489444) |
| DLL SHA-256 (CI staging log) | 2ce96953ed05de650f0a6a6ce5f6cfa09b388ff89072baa41571e9b959ee22c3 |
| Attachment evidence | [#35 GREEN 3/3](https://github.com/giorgioherma/G-CET_Runtime_Profiler/actions/runs/46338390481) |
| Official CET 1.37.1 ASI SHA-256 | 43a7b94698979703f9dfa2b0950607c9a88f53b84bbf09a8e593c7e218d41059 |
| Existing profiler ASI #104 SHA-256 | 9408a598fc5d3bc4f38f6a6cb78e0639eb829291aeb93d16dedcbe118b241045 |
| Profiler matched PDB SHA-256 | d9e8a8d494e948fc7d91831474978ff215b3c6aeea60d5dd3f4ad7f30b64b32b |
| Original profiler build | [run 41358056913](https://github.com/giorgioherma/G-CET_Runtime_Profiler/actions/runs/41358056913), artifacts 13103784896 / 13104262551 |
| GCO reference | existing #1158 experimental / #1159 native replacement eligibility; no new build or pin change for #119 |

Windows and Linux CI passed. #35 jobs: entry-lifecycle-windows (actual emitted gates, native Windows exceptions, concurrent dispatch, FH4/RAII, restoration); release-pdb-proof (official compiled image/layout); pinned-profiler-pdb-proof (matched existing binary/layout). Portable suite exercises 2000 synchronized cross-thread wake/sleep cycles, foreign identity, release, Clear and stale handles; actual emitted r14/r15 gates and discovery tails execute across threads in Windows fixtures. Fixtures are not live wake proof.

Runtime tested target CP2077 2.31 / CET 1.37.1 / RED4ext 1.30.0; keep current winning MO2 overlay. Back up working DLL and keep downloaded artifact locally (Actions retention is finite). Only replace red4ext/plugins/G-NativeRuntime/G-Engine.dll with game closed for ABI-compatible native experiments; retain G-Native.locations and existing optimization pass. The supplied game log does not independently hash the loaded DLL: #119 identity is from CI + user-reported installation, not a live binary hash measurement. Do not downgrade it silently via old package pin.

## 3. Implementation map and invariants

- Resolver owner (dev/resolver-profiler-handoff): src/G.CETProfiler.Core/Services/ZeroEngineObserverDemandSource.cs installs/reconciles source-proven host/router/Scheduler demand hooks, including legacy PlayerAction. Canonical modules/G-CET/Scheduler.lua owns wake/sleep. Existing five RTTI functions GCETObserverPrepare, Bind, SetDemand, Release, Retire. Preserve generator order generic 0-Engine -> native integration -> generic finalization -> source-aware semantics, and partial/complete/idempotent source recognition.
- Native owner: native-static-locations/src/Plugin.cpp exposes existing functions; bounded cold trace (48 entries per process), normal hot-path diagnostics disabled. CETLiveObserver.cpp installs the existing five-site transaction under actual CET exclusive SRW lock, uses exact TLS ExecuteChain scope and target RTTI identity under shared lock. Discovery no longer filters by preparation thread.
- CETDispatchIdentity.hpp/.cpp: exact on-disk binary and loaded mapped image verification, matched PDB owner/dispatcher layout. Both binaries share chain 120 bytes, Before/After/Override vectors 32 bytes, Context owning element 8 bytes, actual embedded SRW mutex. Separate official/profiler layout descriptors only; same execution mechanism.
- CETObserverBinding.hpp: one existing sole-Before record, immutable published chain/trampoline/scripting/context/storage identity; cold mutation serialized, release-published atomic sleeping handle; epoch/token invalidation. Initially active. Cross-thread wake/release revokes authorization; final atomic read in gate is the decision point. No hot dispatch lock. Existing in-flight dispatch already admitted before a wake is not retroactively restarted. A changed identity is conservatively refused within the attachment; same identity can rebind with fresh epoch. Do not rewrite published identity behind readers.
- CETStacklessGate.hpp: two stackless r14/r15 pre-marshalling gates preserve stock-empty edge and flags, check exact chain/membership/storage, no After/Override/GC, epoch and final sleep. Otherwise stock. The dormant route jumps to the original empty branch; the original game function still executes. CETObserverIslands.hpp: same discovery/locked Clear islands. CETGuardTransaction.hpp/CETCompletedUnwind.hpp: preserve original SRW ownership, exception/unwind and safe rollback/retirement; retain uncertain resources rather than unsafe free.
- Existing generic IndividualObserverBindings table and all-Before aggregate are experimental research only; live mixed-chain per-context identity/admission/skip edges are NOT implemented. Current live attachment has one target/session and one immutable identity, not a general multi-target service. One-shot Lua prepare can miss transient not-ready conditions; global retirement is conservative. Generalization requires addressing these without duplicating policy or loosening safety.
- Exact pinned profiler geometry: guard 0x11361f (r15) and 0x113f14 (r14); ExecuteChain 0x1147e0; locked Clear 0x1131a2 (NOP+MOV, UHANDLER/FH4 personality 0x5b5736). Official guard 0x10834f and 0x108b41; ExecuteChain 0x1092d0; Clear 0x107f0c (handlerless). These are exact compiled CET admission evidence, NOT mod-source version locks. Do not hard-code unrelated mod versions or extrapolate skip edges to unknown binaries. Mixed Before/After candidate loops remain read-only research until actual identity, liveness, unwind, original effects and mutation contracts proved.

## 4. Actual game evidence

User-supplied logs, no raw private files committed. Local timestamps as recorded:

| Log | Prepare | Bind | Demand / exit |
| --- | --- | --- | --- |
| g-engine-2026-11-30-02-50-07.log (#118) | 02:50:40.392 thread 20364, result 1 attached-official | 02:52:04.606 thread 18792, result 0 bind-no-live-owner-session | retire 02:52:04.734 on 20364 |
| g-engine-2026-11-30-03-07-37.log (#119 official) | 03:08:09.901 thread 16572, result 1 attached-official | 03:09:21.188 thread 23040, result 1 bound-exact-sole-before | same timestamp/thread sleep result 1 sleep-accepted; exit 03:10:27.071 |
| g-engine-2026-11-30-03-12-55.log (#119 profiled) | 03:13:26.694 thread 18236, result 1 attached-pinned-profiler | 03:14:27.910 thread 23536, result 1 bound-exact-sole-before | same timestamp/thread sleep result 1 sleep-accepted; exit 03:16:31.436 |

All five native producer lanes registered in the two #119 logs, no reported native errors or premature retirement. Running-state exit logged session invalidation; this is not independently verified full hook restoration or unload cleanup. No live wake transition observed in these three earlier logs; subsequent temporary-subscriber wake/sleep test is recorded below. Profiler capture starts after bind/sleep; zero OnAction preparation is not a claim about startup, all gameplay or active demand.

## 5. Measured controlled capture comparison (reopened raw archives)

Baseline GCO-Capture-30112026_022459.zip (previous unsuccessful dormancy), after GCO-Capture-30112026_031246.zip (#119). User reports same controlled reduced stack/route. Both WORLD; each has all 45 CET and 24 GRSP file hashes matching collection.json, PresentMon CSV hash matching, PresentMonStopVerified true. Restored=false at collection time in both; later restore not independently proven by archive. No source inventory inferred from capture. Values below directly extracted from CET_Summary.json, Native_PreDispatchPressure.csv, LuaNative_Callsites.csv, GRSP_Summary.json, and recomputed from positive MsBetweenPresents in PresentMon.csv (linear percentile).

| Metric | Baseline | #119 | Observed change |
| --- | ---: | ---: | ---: |
| CET capture seconds | 83.543593 | 84.093 (rounded summary) | comparable |
| PURE OnAction prep calls | 99180 | 0 | -100% |
| PURE OnAction owner-zero positive bytes | 51276060 | 0 | -100% |
| PURE OnAction owner-zero positive ops | 297540 | 0 | -100% |
| PURE OTHER calls / bytes / ops | 355 / 129930 / 710 | 348 / 127368 / 696 | still observed |
| OVERRIDDEN OTHER calls / bytes / ops | 141 / 93059 / 701 | 152 / 89740 / 668 | still observed |
| Total positive allocator growth MiB | 58.829573 | 10.380763 | -82.35% |
| Positive MiB/s | 0.704178 | 0.123444 | -82.47% |
| Positive requests | 419976 | 126304 | -69.93% |
| Positive requests/s | 5027.028 | 1501.957 | -70.12% |
| Unscoped + overflow MiB | 49.114072 | 0.344521 | -99.30% |
| Observed GC object births | 49180 | 50672 | +3.03% |
| Collector ms/s | 8.321411 | 0.933207 | -88.79% |
| Collector total ms | 695.2006 | 78.4761 | -88.71% |
| Incremental collector calls | 44991 | 5280 | -88.26% |
| Completed cycles | 13 | 1 | -92.31% |
| Max incremental step ms | 7.6756 | 6.3384 | observed |
| CET measured calls | 138924 | 40844 | -70.60% |
| CET exclusive ms/s | 21.699931 | 20.458982 | -5.72% |
| 0-Engine calls | 109118 | 10214 | -90.64% |
| 0-Engine exclusive ms/s | 14.047488 | 13.161135 | -6.31% |
| GRSP exclusive instrumented ms/s | 0.695306 | 0.602387 | separate, nonadditive |
| PresentMon frames | 4906 | 5042 | observed |
| PresentMon elapsed sum seconds | 83.5432713 | 84.0752781 | comparable |
| Average FPS | 58.724059 | 59.970066 | observed |
| P95 ms | 18.047525 | 17.820295 | observed |
| P99 ms | 32.135705 | 18.971580 | observed |
| P99.9 ms | 71.221193 | 21.655741 | observed |
| Worst ms | 103.246 | 25.0348 | observed |
| Frames >33.3 ms | 49 | 0 | observed |
| Frames >50 ms | 20 | 0 | observed |
| Sampled 0-Engine updates with __gcetPoseNative | 38/38 | 33/33 | Project A retained |
| Sampled GetWorldPosition/GetWorldOrientation/ToEulerAngles | 0/0/0 | 0/0/0 | no sampled fallback |

OnAction method hash 9658066991423262154; CSV explicitly ClassAttribution=NOT_PROVEN and SubscriberAttribution=NOT_PROVEN. Baseline records one sampled 0-Engine PlayerPuppet::OnAction observer (registration 57); log separately proves actual exact sole-Before binding. Do not attribute method-group totals universally to a mod/class. Native stages overlap pre-dispatch; unscoped overlaps total allocator growth. No additive totals. Existing profiler still records unrelated rows and ordinary Lua/REDscript workload: this is real avoidance of preparation before observation, not a new profiler filter.

Positive allocator growth is not retained memory, GC objects or total process memory. GC births did not fall; raw bytes/operations did. Heap starts differ (20.967773 vs 15.754883 MiB), ends 18.150391 vs 21.455078 MiB; GC cycle counts depend on capture boundaries/heap state. Total native CPU and dispatcher avoided-work time are NOT_MEASURED separately; CET exclusive timer excludes other engine work and cannot establish whole-CPU improvement. No sum with GRSP. Do not promise FPS or attribute all hitch improvements from one pair; repeat A/B with matched warm-state, GC helper, FPS cap, settings and phases. Current improvement is measured on this stack only. Full stack may have mixed observers, active demand and different bottlenecks.

### Evidence fingerprints for private reproducibility

Do not commit private original mods, capture ZIPs, user paths or raw logs. Preserve files locally/in project resources. SHA-256 fingerprints (not source eligibility gates):
- GCO-Capture-30112026_022459.zip: c009be43ecacc0d47d51504c9f4ebbcb0620f9cc4b26c91b2345b92a6d2a8408
- GCO-Capture-30112026_031246.zip: d63ac75a3cef3ebc8729ed9837fafe33796f1c86527a84c8df4ee08d489218a7
- g-engine-2026-11-30-02-25-10.log: 8aa5f47873df1e57314fe14f99be89e876822fbe477a5b3a79e17a036a19c954
- g-engine-2026-11-30-02-50-07.log: 10b3d9c5c58a34d7da50711776b253039861d873b777c446d7c7b448fedce663
- g-engine-2026-11-30-03-07-37.log: 337b9bbaa1f1880d12a8b924e9e40e02205f5b80e8d307c18e6d4e4476416441
- g-engine-2026-11-30-03-12-55.log: c9b8ff9d6f8858751232972805b0ae7719f432a163972acfc3e7e10c9518378a
- 0-EngineOURpatch.zip: e8286027522413039788e31442abd87a7b58c0e14a998a4805afd0a9e285ad4c
- 0-EngineORIG.zip: e55bbaad091a6fe52d531c07506b3260fb2c171db94361e134f84d702de87571

## 6. New-chat continuation — ordered next objectives

Authoritative assignment: [GCO CURRENT-TASK](https://github.com/giorgioherma/Gs-Cyberpunk2077_Optimizations/blob/main/CURRENT-TASK.md). The following is the technical handoff supporting it, not a competing task queue. Do not restart research, undo working #119, create a new architecture, or require a full GCO build for each native iteration.

1. **Preserve #119; first live temporary-subscriber cycle passed (follow-up below). Validate remaining real-mod wake parity.** On same small controlled stack choose an existing real eligible PlayerAction subscriber (or a narrowly scoped reversible fixture if none exists, explicitly distinguished from real mod behavior). Exercise sleep -> wake before next callback -> observed callback delivery -> sleep, repeated, same-dispatch transitions, legitimate active input, cleanup and reentry/reload. Log accepted transitions and compare callback effects/order to stock. Confirm an unrelated/mixed registration is not suppressed. Cross-thread publication tests are already green; real Lua VM ordering/reentrancy and already-in-flight callback boundaries must be established. Capture matched active and dormant phases; no synthetic performance claim. Keep rollback. No blanket conclusion that every engine callback is skippable.
2. **Audit existing dormancy outputs, not new semantics.** Inspect current effective Lua (stock/partial/optimized) and generated demand paths. Inventory actual callback families, native registration ownership, phase, active predicates, wake ordering, cleanup and recurring cost. Start from already optimized Lua; native mirrors decisions. Prioritize reusable high-frequency families and measured pre-dispatch savings, not fixed mod lists. Distinguish sole-Before host, mixed observers, After, Override, GC obligation, unknown identity and non-observer polling. Keep Project A producer cadence and synchronous reads separate.
3. **Generalize existing live attachment and binding.** Current one-target session/immutable record is a limitation, not the final design. Reuse the existing transaction, exact-image layouts, Scheduler API and demand table; bind exact actual context identity only from proven invocation, support multiple eligible registrations/targets without separate adapters or global retirement for harmless individual refusal. Establish stable keys across chain relocation, append-only registration and invalidation at Clear before reuse, versioned publish lifetime, reentrant/nested callback and cross-thread handling, cold update vs hot O(1) checks. Never let stale sleep authorization survive wake, unload, unknown membership or loss of proof. Prove behavior and cost in official AND unchanged profiler image. No blindly copied assembly addresses.
4. **Mixed-chain handling.** Whole pre-marshalling skip only if all current Before contexts are proven asleep, no unknown/After/Override/GC, and no original dependency. Otherwise preserve shared preparation. Individual Before skip only at exact proven loop boundary before its own Lua temporaries, recheck demand per iteration for same-dispatch wake; After evaluated after original because original may wake it. Preserve stock Override and error/GC/lifecycle behavior. Existing IndividualObserverBindings aggregate and Windows machine-code fixtures are a foundation, not proof of actual mixed-loop identity. Keep bounded memory, collision refusal scoped, original calling convention and unwind. Test active/mixed/unknown, late append, pointer reuse, reload, reentrancy, concurrent retirement and cross-thread wake. Measure actual net cost; a mixed individual skip is not whole-marshalling elimination.
5. **Adopt generically in Resolver only where necessary.** Reuse Scheduler.Demand and already existing Lua dormancy activation. No per-mod semantic rules or duplicated wake predicates. Structural admission, source drift/partial completion, one generation from untouched source, combined output and repeat zero changes. If compatible existing pass already exports demand, native-only experiments need no regeneration. Batch CI per affected owner. Full mod stack only after foundational validation on reduced stack, then expand controlled coverage and heavier triggered workload. Preserve every incompatible callback stock.
6. **Measurement and milestone integration.** Use repeated matched A/B and actual active gameplay, capture rate/bytes/ops/GC/time and frame delivery, native physical acquisitions/actual net cost where available. Report missing counters, no extrapolated full-stack gains. Native-only DLL artifact delivery remains independent; combine into GCO only on explicit approved validated milestone, current production pins and untouched official/profiler ASIs preserved. No new REDscript/framework task. Continue independent safe work rather than halt at every candidate; never promote unsafe or unvalidated paths.

Read AGENTS, CURRENT-TASK, architecture and LATEST-WORK in GCO and relevant CET branches first. Keep one existing implementation. 

## 2026-11-30 follow-up — first complete live sleep → wake → sleep cycle

**PASS, one temporary subscriber on the controlled stack, existing #119 unchanged.** Retrieved exact private library log `g-engine-2026-11-30-03-33-02.log` and verified:

| Local time | Thread | Operation | Result |
| --- | ---: | --- | --- |
| 03:33:29.269 | 23532 | prepare | 1, attached-pinned-profiler |
| 03:34:38.582 | 15808 | bind | 1, bound-exact-sole-before |
| 03:34:38.582 | 15808 | sleep | 1, sleep-accepted |
| 03:34:55.371 | 23532 | wake | 1, wake-accepted |
| 03:35:55.279 | 23532 | sleep | 1, sleep-accepted |

All five Project A lanes registered. Owner reports temporary Lua subscription caused wake, delivered 50,854 callbacks, and unsubscription returned demand to sleep after approximately 59.908 s. Callback count and subscriber operations are owner-reported test observations, not counters in the retrieved native log. The log confirms accepted transitions across threads; it does not itself prove callback-by-callback parity, post-sleep dispatch count, repeated cycles, reload/restoration or full-stack safety. No new capture, build or code change in this test. Prior matched dormant-capture allocation measurements remain the evidence for pre-marshalling elimination; no new savings inferred from this active test. Keep original private log out of Git.

First live reactive cycle now complete (supersedes earlier no-live-wake statements). Next batch: (1) extend existing binding to multiple targets, (2) mixed observer chains, (3) generic connection of additional existing Lua dormancy decisions, (4) full mod stack after reduced-stack validation. Carry repeat cycles, actual real-mod gameplay parity, same-dispatch ordering, reload/cleanup and mixed/foreign fallback as acceptance tests through development; do not reopen completed first-cycle test as a blocking task. Preserve #119 exact artifact/source/hash, no new architecture, no separate profiler optimization or pin promotion.
