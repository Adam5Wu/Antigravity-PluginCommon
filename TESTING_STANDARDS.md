# Testing and Performance Standards

Each plugin repository keeps its own `tests/Run-ProgrammaticChecks.ps1` orchestrator and consumes shared RAMDisk scratch helpers from `shared/ps/TestRamScratch.ps1` alongside test-runner, CLI discovery, ordering, budget, encoding/docs, and lint utilities under `shared/test/`.

## Aligned Runner Interface

Every repository test runner uses `shared/test/TestRunnerCore.ps1` (`Invoke-AgyTestSuiteMatrix`) and accepts a consistent set of command-line switches so local runs and reusable GitHub Actions workflows behave uniformly across plugins.

| Flag | Behavior |
| :--- | :--- |
| `-Only` | Runs only the specified comma-separated or array list of sub-suite names or group aliases. |
| `-MaxWorkers` | Overrides automatic CPU and SMT worker concurrency (`MaxParallel` alias supported where applicable). |
| `-Sequential` | Disables parallel sub-suite execution (alias `-Serial`) and applies the selected test order to outer sub-suites; reserved strictly for triaging or reproducing failures rather than routine verification. |
| `-Order` | Sets intra-file test order (shuffle, reverse, or canonical), defaulting to shuffle. |
| `-OrderSeed` | Sets a positive 32-bit integer seed for deterministic shuffle replay; auto-generated when omitted. |
| `-NoRamTemp` | Disables automatic CRB RAMDisk scratch redirection and keeps system temporary directories. |
| `-JsonReport` | Writes structured timing, pass, fail, skip, order metadata, and budget-breach results to a JSON file. |
| `-QuietPass` | Suppresses verbose output from passing suites while preserving failure details and budget warnings. |
| `-CiOnly` | Reserved for GitHub Actions CI to restrict execution to host-independent suites without host SDK or kernel driver installs; local development runs the full suite by default. |

All master runners bind parameters with `PositionalBinding = $false` and rely on `TestRunnerCore.ps1` for gated once-per-run environment probing with `finally` restoration. Host SDK loader probing runs only when `-CiOnly` is unset and a selected suite requests loader exposure, browser probing runs only when a selected suite sets `RequiresBrowser`, and Node probing runs only when a selected suite has `Kind = 'mjs'` or opts in explicitly via `UsesNode = $true`.

## Targeted Local Testing Policy

Default no-flag runner invocations always execute the full repository verification matrix.

- For routine local development changes touching at most half (50%) of project modules, developers may run targeted `-Only` selections covering the affected modules plus any affected `CiSafe = $false` suites (such as host-dependent CRB agent-tooling or cross-plugin synergy suites skipped by CI `-CiOnly`), relying on commit-triggered GitHub Actions workflows for full `-CiOnly` and lint coverage.
- Full local parallel shuffled verification is mandatory whenever more than half of project modules change, whenever shared test, runner, or packaging and registration infrastructure changes (`shared/` submodule bumps, runner cores, `TestKit`, `Register-Plugin.ps1`, or `Build-PluginRelease.ps1`), or before any release cutover.

## Order-Independent Execution and Scheduling

All test suites must pass regardless of case execution order. By default, intra-file test cases run in randomized order using a deterministic seed that is printed at startup and recorded in JSON reports for exact replay.

- PowerShell suites use `shared/test/TestAssertions.ps1` (dot-sourcing `TestOrder.ps1` with `$script:AgyTest*`-scoped state, `Initialize-TestSuiteState`, `Assert-True`, `Assert-Equal`, `Assert-Throws`, `Register-TestCase`, `Invoke-TestCase`, `Invoke-RegisteredTestCases`, and fail-closed `Complete-TestSuite`) or equivalent ordered-execution harnesses that fail closed if any registered case was never executed.
- JavaScript suites use `orderGuard.mjs` (and `TwoClickArmController` `now` clock injection in `ui/twoClickArm.js` for deterministic guard and countdown tests without real sleeps) and Python suites use `test_order.py` (located under `shared/test/` so release packaging excludes them).
- Runners propagate `AGY_TEST_ORDER` and `AGY_TEST_SEED` to child processes, pre-order equal-weight parallel suites with `Get-OrderedTestItems` before stable weight-descending dispatch, and record orderMode and orderSeed in `Write-PerfBudgetSummary` output.
- Outer parallel runs are the standard mode for all routine verification checks (shuffle, reverse, and canonical), scheduling sub-suites heaviest-first (longest processing time) with CPU/SMT-aware bounded workers (`Resolve-AgyTestMaxWorkers`) and process-tree cleanup in finally blocks to stay within wall-clock budgets. Reserve sequential mode (`-Sequential` / `-Serial`) strictly for triaging or reproducing failures, where it applies the active order mode to outer sub-suite selection.
- Local test runners serialize cross-repository runs on the `Local\Antigravity-TestRun-Queue` named mutex backed by a 4 KB memory-mapped holder-info block (project, PID, and UTC start time) with crash recovery on abandoned mutexes, configurable wait timeouts (TestQueueTimeoutSec / AGY_TEST_QUEUE_TIMEOUT_SEC), opt-out (-NoTestQueue), re-entrancy guard (AGY_TEST_QUEUE_HELD), and post-queue drive-pool discovery via ResolveDrivePool.
- Parallel dispatch caps concurrent browser suites unconditionally via `-MaxBrowserWorkers` (defaulting to 2, override via AGY_TEST_MAX_BROWSER_WORKERS) and, when Hyper-V Dynamic Memory balancing is active with workers in flight, gates additional concurrent launches on live free commit (768 MiB for browser suites and 512 MiB for non-browser suites), performing at most one 1024 MiB warm-up when idle before launching the next suite so forward progress is always guaranteed.
- For parallel PowerShell suites without custom launch resolvers, `TestRunnerCore.ps1` maintains a bounded persistent worker pool that executes each suite inside a fresh isolated child runspace (restoring environment variables and working directory between jobs and respawning on timeout or crash). Suites that require an independent OS process opt out with `IsolatedProcess = $true`.
- Default worker sizing queries processor core/thread topology and hypervisor state, counting physical cores at full weight and hyperthreads at half weight (`floor(P + 0.5 * (L - P))`, or `floor((L / 2) * 1.5)` on flat SMT hypervisor hosts), reserving 1 core for local responsiveness while leaving 0 reserve in CI, clamping to available drive-pool letters when `DriveQuota` is set, and honoring `MaxWorkers`, `AGY_TEST_MAX_WORKERS`, and `AGY_CPU_SMT` overrides.
- Every test case must isolate its own temporary directories, ports, sidecar data directories, and environment or working-directory restorations inside try/finally blocks.

## RAMDisk Test Scratch Adoption

Local test runners automatically acquire an isolated ephemeral scratch directory on the active Cached RAM Build volume via `Enter-TestRamScratch` and clean it up via `Exit-TestRamScratch` in `shared/ps/TestRamScratch.ps1`. Because `TestRamScratch.ps1` lives under `shared/ps/`, release packaging excludes it by default unless explicitly opted in via `-SharedInclude` (`shared_include` in `plugin-release.yml`).

- Acquisition reads CRB state using `CACHED_RAM_BUILD_DATA_DIR`, `ANTIGRAVITY_APP_DATA_DIR`, or the default user profile path under `~/.gemini/antigravity`, verifies free space and non-reparse ancestors, writes a process-verified test lock, fails closed on unreadable or corrupt lock files, and skips automatically in CI, under `-NoRamTemp`, or inside re-entrant child workers.
- Callers supply `-EstimatedRamDiskMB` alongside optional `-AdditionalRamTargetMB`, `-AdditionalRamMinMB`, and `-SkipMemWarmup` (or AGY_TEST_SKIP_MEM_WARMUP=1) so `Enter-TestRamScratch` runs a single proportional Hyper-V Dynamic Memory warm-up up to 4096 MiB, falls back to system TEMP with reason low-vm-commit when free commit cannot reach the minimum floor, and lets `Invoke-AgyTestSuiteMatrix` degrade to sequential mode when final free commit stays below 768 MiB.
- With the default `-MinFreeMB = 0`, headroom checks synchronize dynamically with CRB's `build.lowSpaceWarnPct` setting (clamped to 5–20% of total volume size, defaulting to 10%); callers passing a positive `-MinFreeMB` override that percentage floor explicitly.
- While active, TEMP and TMP point to the RAMDisk run directory, while any existing `AGY_TEST_FIXED_TEMP_DIR` and `CRB_TEST_FIXED_TEMP_DIR` values are preserved across nested or re-entrant calls for fixed-disk staging checks and cross-run coordination locks.

## Slowest-First Summary and Budgets

Every test runner invocation finishes by calling `Write-PerfBudgetSummary` from `shared/test/TestPerfBudget.ps1`, which prints a slowest-first summary table listing each sub-suite, its status, elapsed seconds, and summary details alongside overall pass, fail, and skip counts. `Write-PerfBudgetSummary` constructs and returns `JsonPayload` unconditionally on its summary object (even when `-JsonReport` is omitted) containing the 14 standard suite-level fields: totalElapsedSeconds, cumulativeElapsedSeconds, parallelWorkers, parallelUtilization, minParallelUtilization, totalBudgetSeconds, suiteBudgetSeconds, budgetBreached, totalPassed, totalFailed, totalSkipped, orderMode, orderSeed, and suites. Queue wait time and VM memory warm-up time are measured before the suite stopwatch starts and reported separately on the matrix result so neither inflates totalElapsedSeconds or distorts parallelUtilization.

- Elevated Execution writes an additive-superset `-JsonReport` combining those 14 suite-level `Write-PerfBudgetSummary` keys with 8 case-level diagnostic keys (repoRoot, psVersion, elapsedMs, totals, byArea, byTier, modules, and results), allowing CI and tooling to read suite budgets and per-case breakdowns from one file.
- Keep total suite wall-clock runtime at or below the 180-second soft target. Runs exceeding 180 seconds pass without a `[PERF-BUDGET]` breach only when multi-worker parallel execution (`ParallelWorkers > 1`) achieves average parallel utilization strictly above 85% (`cumulativeElapsedSeconds / (totalElapsedSeconds * parallelWorkers) > 0.85`).
- Keep each individual sub-suite runtime at or below 60 seconds during normal parallel execution before mandatory performance optimization triage (and at or below 45 seconds when timing an individual sub-suite in isolation during optimization).
- When the 180-second total budget is breached without parallel-utilization exemption, or when any sub-suite exceeds 60 seconds, the summary emits a `[PERF-BUDGET]` warning banner as an advisory diagnostic to guide suite splitting, fixture caching, or parallel execution. Local runs execute the full suite by default (skipping redundant `-CiOnly` runs locally), while `-CiOnly` is reserved for GitHub Actions CI.

## Isolation, Linting, Encoding, CLI Discovery, and Packaging Checks

Automated tests must never modify live installed plugins, host SDK files, or system directories. Always pass isolated temporary paths to plugin registration scripts and use environment overrides for sidecar data directories. Shared tool discovery helpers (Node, host SDK or mock loader, Chromium, Python, Ruff, and ESLint) live in `shared/test/TestCliResolvers.ps1`.

Lint execution via `shared/test/Invoke-PluginLint.ps1` (PSScriptAnalyzer, ESLint, and Ruff) is GitHub-only by default: reusable CI and release workflows enforce it automatically on GitHub Actions, and developers may run it manually when needed, while local master runners omit the Lint sub-suite and keep the fast `EncodingAndSyntax` suite backed by `shared/test/Invoke-RepoEncodingAndDocsCheck.ps1` (with parallel JavaScript checks via `shared/test/checkSyntax.mjs`). PowerShell source, module, and data files must use UTF-8 with BOM, whereas JSON, JavaScript, Python, YAML, TOML, SVG, and Markdown files must use UTF-8 without BOM. Documentation checks enforce [DOCS_STYLE.md](DOCS_STYLE.md) rules (at most 15 inline code spans per 100 prose words, zero broken relative links, zero stale timing claims, and zero personal path literals or caller-configured `extra_forbidden_doc_tokens`).

Each plugin's verification suite must also validate standalone release packaging built by `shared/ps/Build-PluginRelease.ps1` by unpacking the versioned plugin zip archive into a clean temporary directory without git or submodules, verifying `SHA256SUMS.txt` SHA-256 digests against the built assets, checking dynamic manifest-driven version parity across plugin and sidecar manifests, importing the unpacked sidecar entrypoint in standalone Node ESM without a host loader alongside classic-UI bundle verification, confirming excluded files such as `TODO.md`, `scripts/`, and unrequested optional `shared/` files are absent, running `Register-Plugin.ps1` against an isolated destination root, invoking `shared/test/Invoke-RepoEncodingAndDocsCheck.ps1 -CheckRelativeLinksOnly` on both the unpacked archive and copy-mode registered directory (never `-LinkSource` installs) to enforce strict root-contained relative links while skipping `sidecar:` URIs, and asserting that all required runtime files exist with zero stale files or Python bytecode caches left behind.

## Headless Browser UI Testing

Each plugin includes a browser UI sub-suite powered by the shared zero-dependency Chrome DevTools Protocol driver and contract-faithful mock loader in `shared/test/`. Suites open pages through `browser.withPage` so page teardown and `AGY_BROWSER_ARTIFACT_DIR` failure artifact capture stay consistent and isolated outside runtime folders.

- Render side-pane UIs at a 420x800 viewport and exercise real user workflows against the live loopback sidecar server.
- Enforce the Antigravity `plugin://` classic-script invariant: sidecar UIs must serve bundled classic scripts rather than ES module script tags or CORS-mode module fetches, which the desktop host's custom scheme handler rejects at runtime. By default, `assertClean` in `test/headlessBrowser.mjs` inspects the DOM and CDP network events to fail on any module script element or CORS-mode script request unless a negative test explicitly passes `allowModuleScripts: true`.
- Resolve the host SDK automatically on developer machines and fall back to the shared mock loader (`Resolve-SidecarSdkLoaderOrMockUri`) during CI runs where the desktop host is absent.
- Honor the `ANTIGRAVITY_TEST_BROWSER` override when locating Chrome or Edge. Fail hard in CI if no browser binary exists; report skip locally only when no Chromium executable is installed.
- Capture failure screenshots, DOM snapshots, and diagnostic logs under `AGY_BROWSER_ARTIFACT_DIR` so GitHub Actions uploads them automatically when a run fails.
- Keep existing unit and fake-DOM UI suites intact alongside the browser UI suite.
- Reproducible Dark/Light documentation screenshots use `shared/test/screenshotHarness.mjs` (`parseScreenshotArgs`, `capturePanelThemes`, `composeSideBySidePng`, `assertValidPngBuffer`) and calibrated `HOST_THEME_PALETTES` inside `browser.withPage`, injecting the mock loader via `--import=./shared/test/mockSidecarLoader.mjs` or `UseSidecarLoader = $true`.
- Each UI plugin registers a zero-pixel-diff `ScreenshotCheck` sub-suite (plus `ScreenshotModalCheck` in Elevated Execution) passing `Arguments = @('--check')` or `@('-Check')` (using `TestRunnerCore`'s `Arguments` property, never `Args`). Dry-run verification enforces runtime hygiene via `page.assertClean`, validates DOM selectors and `#panel-version` badges, checks in-memory PNG signatures and dimensions, and guarantees zero directory or file writes.
