# Testing and Performance Standards

Each plugin repository keeps its own `tests/Run-ProgrammaticChecks.ps1` orchestrator and sources shared environment discovery and timing-summary helpers from `shared/ps/TestEnvResolvers.ps1`.

## Aligned Runner Interface

Every repository test runner must accept a consistent set of command-line switches so local runs and reusable GitHub Actions workflows behave uniformly across plugins.

| Flag | Behavior |
| :--- | :--- |
| `-Only` | Runs only the specified comma-separated or array list of sub-suite names. |
| `-Sequential` (alias `-Serial`) | Disables parallel sub-suite execution for deterministic serial runs or debugging. |
| `-JsonReport` | Writes structured timing, pass, fail, skip, and budget-breach results to a JSON file. |
| `-QuietPass` | Suppresses verbose output from passing suites while preserving failure details and budget warnings. |
| `-CiOnly` | Restricts execution to host-independent suites suitable for GitHub Actions without `sidecar_sdk` or kernel driver installs. |

## Slowest-First Summary and Budgets

Every test runner invocation finishes by calling `Write-PerfBudgetSummary`, which prints a slowest-first summary table listing each sub-suite, its status, elapsed seconds, and summary details alongside overall pass, fail, and skip counts.

- Keep total suite wall-clock runtime at or below 180 seconds.
- Keep each individual sub-suite runtime at or below 30 seconds.
- When either threshold is exceeded, the summary emits a `[PERF-BUDGET]` warning banner as an advisory diagnostic to guide suite splitting, fixture caching, or parallel execution.

## Isolation, Encoding, and Packaging Checks

Automated tests must never modify live installed plugins, host SDK files, or system directories. Always pass isolated temporary paths to plugin registration scripts and use environment overrides for sidecar data directories.

PowerShell source and module scripts must use UTF-8 with BOM, whereas JSON, JavaScript, Python, YAML, TOML, and Markdown files must use UTF-8 without BOM. Repository-level encoding checks exclude `shared` and `dist` so submodule files do not interfere with plugin-specific checks.

Each plugin's verification suite must also validate standalone release packaging by unpacking the versioned plugin zip archive into a clean temporary directory without git or submodules, verifying `SHA256SUMS.txt` digests, running `Register-Plugin.ps1` against an isolated destination root, and asserting that all required runtime files exist with zero stale files or Python bytecode caches left behind.
