# Antigravity-PluginCommon

Shared, dependency-free infrastructure, lint configurations, standards, and reusable GitHub Actions workflows for Google Antigravity plugin repositories.

## Overview

Antigravity-PluginCommon provides common PowerShell, Node.js, Python, and browser UI helpers used across Antigravity extension repositories. Each consumer plugin mounts this repository as a git submodule during development and continuous integration, while release packaging and local registration copy only the required runtime files so installed bundles keep zero git or submodule dependencies.

## Installation and Submodule Usage

Consumer repositories mount this repository at `shared` and configure recursive submodule checkouts in continuous integration. When working locally with worktrees, use recursive submodule flags or machine tooling helpers so submodules initialize and clean up automatically.

```powershell
git submodule add -b dev https://github.com/Adam5Wu/Antigravity-PluginCommon.git shared
```

Release archives built through the shared packager (`ps/Build-PluginRelease.ps1`) stream validated runtime entries directly into the distributable zip, exclude `DEVELOPMENT.md`, `TODO.md`, `SLoC.md`, and `sloc.config.json` by default, and unconditionally bundle core shared runtime helpers (LICENSE, PsPrimitives.ps1, SafeDelete.ps1, FileAtomic.ps1, ProcessLiveness.ps1, Mirror-PluginFiles.ps1, JavaScript modules, and UI modules) so standalone installation works without git. Optional runtime files such as `ps/TestRamScratch.ps1` and `py/*.py` are excluded unless explicitly requested with the `-SharedInclude` parameter (or `shared_include` in `plugin-release.yml`), keeping Python runtime bundling decoupled from `has_python`.

## Layout

| Directory | Contents and Purpose |
| :--- | :--- |
| `ps/` | PowerShell 5.1 modules for zero-dependency native quoting, property lookup, and SHA-256 hashing (PsPrimitives.ps1), reparse-safe and long-path deletion (SafeDelete.ps1), atomic UTF-8 file writes (FileAtomic.ps1), Win32 process liveness checks (ProcessLiveness.ps1), bundle mirroring, registration, and atomic manifest writing (Mirror-PluginFiles.ps1), deterministic release packaging (Build-PluginRelease.ps1), Hyper-V Dynamic Memory warm-up (VmMemoryWarmup.ps1), and RAMDisk test scratch management (TestRamScratch.ps1). |
| `js/` | Zero-dependency Node.js ESM helpers for sidecar SDK loading, route registration, and lifecycle bootstrap (sidecarBootstrap.mjs), data directory resolution and ACL hardening (dataDir.mjs), atomic sync/async/JSON writes (fsAtomic.mjs), elevated IPC v2 requests and runtime inspection (elevatedClient.mjs), reparse-safe file deletion (fsSafeDelete.mjs), and classic UI script bundling (classicUiBundle.mjs). |
| `py/antigravity_common/` | Standard-library Python helpers for Antigravity data directories, RAMDisk discovery, and root-subfolder validation. |
| `ui/` | Browser ES modules and shared CSS stylesheets for keyed two-click arming (twoClickArm.js with optional `now` clock injection), floating toast notifications (toast.js), sidecar HTTP API requests (sidecarClient.js), host theme synchronization (themeSync.js), shared `--agy-*` side-pane theme tokens (themeTokens.css), and appended two-click hairline and toast styles (components.css). |
| `test/` | Shared PowerShell test runner and process/assertion/subst/CLI/order/budget/smoke modules (TestRunnerCore.ps1, ProcessCapture.ps1, TestAssertions.ps1, TestAssertPrimitives.ps1, TestSubstDrive.ps1, TestCliResolvers.ps1, TestOrder.ps1, TestPerfBudget.ps1, ReleaseSmokeCheck.ps1, Invoke-RepoEncodingAndDocsCheck.ps1, Invoke-PluginLint.ps1), JS syntax checker (checkSyntax.mjs), headless browser driver with `browser.withPage`, DOM sandbox mock (domSandbox.mjs), screenshot harness (screenshotHarness.mjs), mock sidecar loader, and test-order helpers. |
| `lint/` | Shared PSScriptAnalyzer, ESLint flat configuration, and Ruff lint settings. |
| `.github/` | Composite verification actions (`.github/actions/verify`, `.github/actions/plugin-verify`), repository CI and release workflows (ci.yml, release.yml), and reusable plugin workflows (plugin-ci.yml, plugin-release.yml). |

## Shared Helpers and Workflows

### Core Shared Infrastructure

- **UI Client, Theme Sync, Toast, Two-Click Arm, and Shared Styles**: `ui/sidecarClient.js` exports apiFetch, apiJson, and apiPostJson for sidecar HTTP calls, attaching parsed error payloads onto `err.data` without domain-specific fields; `ui/themeSync.js` exports syncThemeScheme and observeThemeScheme with WeakMap-scoped per-document probes; `ui/toast.js` exports createToastController; `ui/twoClickArm.js` exports TwoClickArmController, createTwoClickButtonManager, and getArmStyleVars; `ui/themeTokens.css` defines canonical `--agy-*` base tokens and solid-button contrast tokens auto-prepended into styles.css by registerClassicUiRoutes; and `ui/components.css` defines layout-neutral `.agy-confirm-*` hairline and `.agy-toast` styles auto-appended after plugin styles.css (with combined mtime cache-busting and unconditional release bundling).
- **Classic UI Bundle Builder**: `js/classicUiBundle.mjs` exports buildClassicUiBundle and createClassicUiBundleServer using Node.js built-in modules to bundle relative browser ES modules into a single strict-mode classic script compatible with Antigravity's plugin scheme, reusing captured module mtimes, enforcing allowed-root realpath containment, and rejecting dynamic imports, circular dependencies, or unsupported syntax with file and line diagnostics.
- **Sidecar Bootstrap, Routes, and ACLs**: `js/sidecarBootstrap.mjs` provides loadSidecarSdk, constructSidecarApp, readSidecarVersion (supporting optional version prefix formatting), injectSidecarVersion, registerClassicUiRoutes (standardizing watched classic bundles, two-stage CSS injection and cache busting, logo, and extra assets), and createSidecarApp (supporting registerSignalHandlers opt-out and guaranteed cleanup on startup errors). `js/dataDir.mjs` exports resolveOwnSidecarDataDir, hardenDataDirAcls, and getCachedUserSid for fail-closed Windows SID caching and icacls ACL setup without redundant subprocess spawns.
- **Atomic File I/O and Wire Encoding**: `js/fsAtomic.mjs` provides writeFileAtomicSync, writeFileAtomicAsync (with async directory creation, Buffer pass-through, and Windows rename retries), and writeJsonAtomicSync. `js/elevatedClient.mjs` exports encodePowerShellWireArgs for safe PowerShell parameter marshaling.
- **PowerShell File, Process, Memory, and Mirror Helpers**: `ps/PsPrimitives.ps1` provides Format-NativeCommandArgument, Join-NativeCommandArgs, Get-AgyPropertyValue, Get-AgySha256Hex, Test-AgyWindowsReservedName, and Get-AgyTestSanitizedUserKey as pure-.NET helpers without Add-Type overhead. `ps/SafeDelete.ps1` guards extended and long paths while safely unlinking junctions without traversal, lazily compiling native types via Initialize-AgySafeDeleteType. `ps/FileAtomic.ps1` provides Write-FileAtomicUtf8 with retry semantics and optional parent creation. `ps/ProcessLiveness.ps1` provides Get-AgyProcessLiveness with lazy Add-Type initialization via Initialize-AgyProcessLivenessType. `ps/VmMemoryWarmup.ps1` provides Hyper-V Dynamic Memory detection, snapshot queries, and sibling-aware memory warm-up under the default `Local\Antigravity-VmWarmup` mutex using lazy Initialize-AgyVmMemoryType native initialization. `ps/Mirror-PluginFiles.ps1` provides Invoke-AgyPluginRegistration, Write-RegisteredSidecarManifest, Test-PluginRegisteredLayout, and post-mirror optional-file pruning in Sync-PluginBundleFiles.
- **Shared Test Runner, Resolvers, SLoC, and Docs Gate**: `test/TestRunnerCore.ps1` handles cross-process test-run queueing, post-queue drive-pool resolution (`AGY_TEST_DRIVE_POOL`), CPU/SMT worker sizing, commit-gated browser dispatch, equal-weight pre-ordering, gated env probing (with explicit `UsesNode = $true` opt-in across script types), and persistent runspace reuse; `test/ProcessCapture.ps1` provides New-AgyProcessStartInfo, Stop-ProcessTreeForce, and Invoke-AgyCapturedProcess; `test/TestSubstDrive.ps1` provides domain-agnostic Invoke-WithTestFileLock, Get-AgyFreeTestDriveLetters, New-AgyTestSubstDrive, and Remove-AgyTestSubstDrive; `test/TestCliResolvers.ps1` resolves Node, host SDK or mock loaders, Chromium, Ruff, ESLint, and Python (`AGY_PYTHON_PATH` plus optional `-ExtraEnvVars` and `-ExtraCandidates` caller hints); `test/TestAssertions.ps1` and `test/TestAssertPrimitives.ps1` provide Assert-True, Assert-Equal, Assert-Throws, and fail-closed ordered case execution; `test/ReleaseSmokeCheck.ps1` provides Invoke-AgyNodeScript and Invoke-PluginReleaseSmokeCheck; `test/TestPerfBudget.ps1` returns unconditional `JsonPayload` data; `test/Update-RepoSlocDoc.ps1` reads convention-discovered root `sloc.config.json` to generate and verify `SLoC.md`; `test/headlessBrowser.mjs` exposes `browser.withPage`, cache-capped Chromium launch flags, calibrated `HOST_THEME_PALETTES`, setTheme, deviceScaleFactor-aware setViewport, and scrollContainerSelector-aware capturePng; `test/domSandbox.mjs` provides makeClassList, makeElement, and createDocumentWindowMock; `test/screenshotHarness.mjs` provides capturePanelThemes and composeSideBySidePng; and `test/Invoke-RepoEncodingAndDocsCheck.ps1` adds `-CheckRelativeLinksOnly` strict root-contained bundle link verification and `sidecar:` URI skipping.
- **Reusable CI and Release Workflows**: `.github/actions/verify` and `.github/actions/plugin-verify` centralize toolchain setup, optional SLoC freshness verification, `Invoke-PluginLint.ps1`, `Invoke-RepoEncodingAndDocsCheck.ps1`, WinPS 5.1 test execution, and browser failure artifact uploads across `ci.yml`, `release.yml`, `plugin-ci.yml`, and `plugin-release.yml`. `plugin-ci.yml` and `plugin-release.yml` accept `extra_forbidden_doc_tokens`, while `plugin-release.yml` also validates release tags against manifest versions and forwards `shared_include` to the packager.
- **Tag-Triggered Repository Release**: `.github/workflows/release.yml` triggers on semantic version tags, verifies matching headings in `CHANGELOG.md`, runs `.github/actions/verify` with `check_sloc: 'true'`, and publishes the GitHub release.

### Cross-Plugin Provider Clients

- **Cached RAM Build Scratch and Data-Dir Clients**: `ps/TestRamScratch.ps1` provides Enter-TestRamScratch with `-MinFreeMB = 0` dynamic `lowSpaceWarnPct` headroom sync, proportional commit warm-up and fallback, `AGY_TEST_FIXED_TEMP_DIR` preservation, Send-AgyCrbIpcNotify, and configurable low-space defaults; `js/dataDir.mjs` (`resolveCrbDataDir`, `sanitizeCrbUserKey`) and `py/antigravity_common/data_dir.py` resolve Cached RAM Build runtime configuration.
- **Elevated Execution Broker Client**: `js/elevatedClient.mjs` emits protocolVersion 2 IPC requests (omitting script on FilePath), exports inspectElevatedRuntime for pure runtime state inspection, aligns ELEVATED_EXIT_CODES, and fails closed with exit code 1203 on truncated SSE streams.

Documentation, testing standards, and release history are maintained in [DOCS_STYLE.md](DOCS_STYLE.md), [TESTING_STANDARDS.md](TESTING_STANDARDS.md), and [CHANGELOG.md](CHANGELOG.md).

## Testing

Run the full local verification suite from Windows PowerShell 5.1 by default to validate encoding, PowerShell AST syntax, unit tests across all three runtimes, and browser UI integration:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Run-PluginCommonChecks.ps1
```

Lint execution via `test/Invoke-PluginLint.ps1` runs on GitHub Actions CI or via standalone manual invocation rather than inside local master runners. Routine local edits touching at most half of project modules may run targeted `-Only` selections for affected modules plus any affected `CiSafe = $false` suites (relying on CI for full `-CiOnly` and lint coverage), while edits above half of modules, shared runner or packaging changes, and release cutovers require the full parallel shuffled run. Pass `-MaxWorkers` to bound concurrency, `-Order` and `-OrderSeed` for deterministic test ordering or replay, `-NoRamTemp` to skip RAMDisk scratch redirection, `-QuietPass` to suppress verbose passing suite output, or `-JsonReport` to write a structured timing report (consumer runners may extend `-JsonReport` with additive case-level fields alongside the 14 standard suite fields). Reserve `-Sequential` strictly for failure triage or reproduction and `-CiOnly` for GitHub Actions CI.

## License

[MIT](LICENSE)
