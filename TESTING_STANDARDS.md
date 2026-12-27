# Testing and Performance Standards

Each plugin repository keeps its own `tests/Run-ProgrammaticChecks.ps1` orchestrator and sources shared environment discovery, RAMDisk scratch, test-ordering, and timing-summary helpers from `shared/ps/TestEnvResolvers.ps1`.

## Aligned Runner Interface

Every repository test runner must accept a consistent set of command-line switches so local runs and reusable GitHub Actions workflows behave uniformly across plugins.

| Flag | Behavior |
| :--- | :--- |
| `-Only` | Runs only the specified comma-separated or array list of sub-suite names. |
| `-Sequential` | Disables parallel sub-suite execution (alias `-Serial`) and applies the selected test order to outer sub-suites. |
| `-Order` | Sets intra-file test order (`shuffle`, `reverse`, or `canonical`), defaulting to `shuffle`. |
| `-OrderSeed` | Sets a positive 32-bit integer seed for deterministic shuffle replay; auto-generated when omitted. |
| `-NoRamTemp` | Disables automatic CRB RAMDisk scratch redirection and keeps system temporary directories. |
| `-JsonReport` | Writes structured timing, pass, fail, skip, order metadata, and budget-breach results to a JSON file. |
| `-QuietPass` | Suppresses verbose output from passing suites while preserving failure details and budget warnings. |
| `-CiOnly` | Restricts execution to host-independent suites suitable for GitHub Actions without host SDK or kernel driver installs. |

## Order-Independent Execution and Scheduling

All test suites must pass regardless of case execution order. By default, intra-file test cases run in randomized order using a deterministic seed that is printed at startup and recorded in JSON reports for exact replay.

- PowerShell suites use shared helpers (`Resolve-TestOrderConfig`, `Get-OrderedTestItems`, `Invoke-OrderedTestCases`) or deferred-execution harnesses that register cases inside a try block, invoke `Invoke-Registered*` execution before the finally block, and fail closed on completion if registered cases were never run.
- JavaScript suites use `orderGuard.mjs` and Python suites use `test_order.py` (located under `shared/test/` so release packaging excludes them).
- Runners propagate `AGY_TEST_ORDER` and `AGY_TEST_SEED` to child processes and record `orderMode` and `orderSeed` in `Write-PerfBudgetSummary` JSON output.
- Outer parallel runs always schedule sub-suites heaviest-first (longest processing time) to stay within wall-clock budgets, while sequential runs apply the active order mode to outer sub-suite selection.
- Every test case must isolate its own temporary directories, ports, sidecar data directories, and environment or working-directory restorations inside try/finally blocks.

## RAMDisk Test Scratch Adoption

Local test runners automatically acquire an isolated ephemeral scratch directory on the active Cached RAM Build volume via `Enter-TestRamScratch` and clean it up via `Exit-TestRamScratch` in a finally block.

- Acquisition reads CRB state using `CACHED_RAM_BUILD_DATA_DIR`, `ANTIGRAVITY_APP_DATA_DIR`, or the default user profile path under `~/.gemini/antigravity`, verifies free space and non-reparse ancestors, writes a process-verified test lock, and skips automatically in CI, under `-NoRamTemp`, or inside re-entrant child workers.
- While active, `TEMP` and `TMP` point to the RAMDisk run directory, while the original fixed-disk path is preserved in `AGY_TEST_FIXED_TEMP_DIR` and `CRB_TEST_FIXED_TEMP_DIR` for fixed-disk staging checks and cross-run coordination locks.

## Slowest-First Summary and Budgets

Every test runner invocation finishes by calling `Write-PerfBudgetSummary`, which prints a slowest-first summary table listing each sub-suite, its status, elapsed seconds, and summary details alongside overall pass, fail, and skip counts.

- Keep total suite wall-clock runtime at or below 180 seconds.
- Keep each individual sub-suite runtime at or below 30 seconds.
- When either threshold is exceeded, the summary emits a `[PERF-BUDGET]` warning banner as an advisory diagnostic to guide suite splitting, fixture caching, or parallel execution.

## Isolation, Encoding, and Packaging Checks

Automated tests must never modify live installed plugins, host SDK files, or system directories. Always pass isolated temporary paths to plugin registration scripts and use environment overrides for sidecar data directories.

PowerShell source and module scripts must use UTF-8 with BOM, whereas JSON, JavaScript, Python, YAML, TOML, and Markdown files must use UTF-8 without BOM. Repository-level encoding checks exclude shared submodule and dist directories so shared tooling does not interfere with plugin-specific checks.

Each plugin's verification suite must also validate standalone release packaging by unpacking the versioned plugin zip archive into a clean temporary directory without git or submodules, verifying `SHA256SUMS.txt` digests, running `Register-Plugin.ps1` against an isolated destination root, and asserting that all required runtime files exist with zero stale files or Python bytecode caches left behind.

## Headless Browser UI Testing

Each plugin includes a browser UI sub-suite powered by the shared zero-dependency Chrome DevTools Protocol driver and contract-faithful mock loader in `shared/test/`. These helpers stay outside runtime folders so release archives and installed plugin bundles never carry browser test code.

- Render side-pane UIs at a 420x800 viewport and exercise real user workflows against the live loopback sidecar server.
- Resolve the host SDK automatically on developer machines and fall back to the shared mock loader during CI runs where the desktop host is absent.
- Honor the `ANTIGRAVITY_TEST_BROWSER` override when locating Chrome or Edge. Fail hard in CI if no browser binary exists; report skip locally only when no Chromium executable is installed.
- Capture failure screenshots, DOM snapshots, and diagnostic logs under `AGY_BROWSER_ARTIFACT_DIR` so GitHub Actions uploads them automatically when a run fails.
- Keep existing unit and fake-DOM UI suites intact alongside the browser UI suite.
