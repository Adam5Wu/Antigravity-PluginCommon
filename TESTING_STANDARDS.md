# Testing and Performance Standards

Each plugin repository retains its own `tests/Run-ProgrammaticChecks.ps1` orchestrator and sources shared environment discovery and budget reporting from `shared/ps/TestEnvResolvers.ps1`.

## Aligned Runner Interface

Every `Run-ProgrammaticChecks.ps1` must support:

- `-Only <string[]>`: run a subset of named sub-suites.
- `-Sequential` (alias `-Serial`): disable parallel sub-suite execution.
- `-JsonReport <string>`: emit structured JSON timing and status results.
- `-QuietPass`: suppress verbose passing output while still printing failures and budget warnings.
- `-CiOnly`: run host-independent checks suitable for GitHub Actions `windows-latest` without `sidecar_sdk` or kernel driver installs.

## Slowest-First Summary and Budgets

Every runner invocation concludes via `Write-PerfBudgetSummary`, printing a table sorted descending by elapsed seconds with pass/fail/skip totals.

- Total run budget: `<= 180 s`.
- Single sub-suite budget: `<= 30 s`.
- Exceeding either limit emits a `[PERF-BUDGET]` warning banner (advisory diagnostic, not a functional failure) to guide parallelization or suite splitting.

## Isolation, Encoding, and Packaging Checks

- Never mutate live host plugins (`~/.gemini/config/plugins/`), host `sidecar_sdk`, or system directories; pass isolated temporary directories to `Register-Plugin.ps1` and data-dir environment overrides.
- Enforce UTF-8 with BOM on PowerShell files (`.ps1`, `.psd1`, `.psm1`) and UTF-8 without BOM on `.json`, `.mjs`, `.js`, `.py`, and `.md` files. Plugin encoding checks exclude `shared/` and `dist/`.
- Verify standalone release packaging by unpacking `<plugin>-vX.Y.Z.zip` into an empty temporary directory without git or submodules, checking `SHA256SUMS.txt`, running `Register-Plugin.ps1` against an isolated `-PluginRoot`, and asserting zero stale files or `__pycache__` artifacts.
