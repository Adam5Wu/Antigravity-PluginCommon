# Antigravity-PluginCommon

Shared, dependency-free infrastructure, lint configurations, standards, and reusable GitHub Actions workflows for Google Antigravity plugin repositories.

## Overview

Antigravity-PluginCommon provides common PowerShell, Node.js, Python, and browser UI helpers used across Antigravity extension repositories. Each consumer plugin mounts this repository as a git submodule during development and continuous integration, while release packaging and local registration copy only the required runtime files so installed bundles keep zero git or submodule dependencies.

## Installation and Submodule Usage

Consumer repositories mount this repository at `shared` and configure recursive submodule checkouts in continuous integration. Pin stable consumer repositories to a release tag (such as `v1.0.0` or `main`), reserving `-b dev` strictly for coordinated pre-release development. When working locally with worktrees, use recursive submodule flags or machine tooling helpers so submodules initialize and clean up automatically.

```powershell
git submodule add https://github.com/Adam5Wu/Antigravity-PluginCommon.git shared
git -C shared checkout v1.0.0
```

Release archives built through the shared packager (`ps/Build-PluginRelease.ps1`) stream validated runtime entries directly into the distributable zip, bundle `assets/*.png` screenshots for offline and installed documentation rendering, exclude `DEVELOPMENT.md`, `TODO.md`, `SLoC.md`, and `sloc.config.json` by default, and unconditionally bundle core shared runtime helpers (LICENSE, PsPrimitives.ps1, SafeDelete.ps1, FileAtomic.ps1, ProcessLiveness.ps1, Mirror-PluginFiles.ps1, JavaScript modules, and UI modules) so standalone installation works without git. Optional runtime files such as `ps/TestRamScratch.ps1` and `py/*.py` are excluded unless explicitly requested with the `-SharedInclude` parameter (or `shared_include` in `plugin-release.yml`), keeping Python runtime bundling decoupled from `has_python`. Tag-triggered release workflows extract release notes directly from `CHANGELOG.md` via `test/Get-ChangelogReleaseNotes.ps1`.

## Layout

| Directory | Contents and Purpose |
| :--- | :--- |
| `ps/` | PowerShell 5.1 modules for zero-dependency primitives, reparse-safe deletion, atomic file writes, process liveness, bundle mirroring, deterministic release packaging, Hyper-V memory warm-up, and RAMDisk test scratch management. |
| `js/` | Zero-dependency Node.js ESM helpers for sidecar bootstrap, data-dir resolution, atomic writes, elevated IPC v2 requests, reparse-safe deletion, and classic UI bundling. |
| `py/antigravity_common/` | Standard-library Python helpers for Antigravity data directories, foreign data-dir guarding, RAMDisk discovery, and root-subfolder validation. |
| `ui/` | Browser ES modules and shared CSS stylesheets for sidecar HTTP requests, host theme synchronization, toasts, two-click arming, theme tokens, and shared confirmation styles. |
| `test/` | Shared PowerShell test runner, process capture, subst drive locks, CLI resolvers, assertions, ordering, perf budget, release smoke check, SLoC summary, changelog notes extraction, docs/encoding gate, lint runner, browser harness, DOM sandbox, and screenshot harness. |
| `lint/` | Shared PSScriptAnalyzer, ESLint flat configuration, and Ruff lint settings. |
| `.github/` | Composite verification actions (`verify`, `plugin-verify`), repository CI and release workflows (`ci.yml`, `release.yml`), and reusable plugin workflows (`plugin-ci.yml`, `plugin-release.yml`). |

## Shared Helpers and Workflows

### Module Reference

| Module | Key Exports & Purpose |
| :--- | :--- |
| `js/sidecarBootstrap.mjs` | `isEntrypoint`, `jsonError`, `loadSidecarSdk`, `constructSidecarApp`, `readSidecarVersion`, `injectSidecarVersion`, `registerClassicUiRoutes`, `registerShutdownHandlers`, `createSidecarApp` — sidecar SDK loading, classic UI/CSS route serving, and lifecycle cleanup. |
| `js/dataDir.mjs` | `getAntigravityAppDataDir`, `isForeignSidecarDataDir`, `resolveOwnSidecarDataDir`, `resolveCrbDataDir`, `isWindowsReservedName`, `validateRootSubfolder`, `sanitizeCrbUserKey`, `getCachedUserSid`, `hardenDataDirAcls` — data-dir resolution (ignoring foreign `sidecar_data` paths) and fail-closed `icacls` ACL hardening. |
| `js/elevatedClient.mjs` | `ELEVATED_EXIT_CODES`, `REQUIRED_ELEVATED_PROTOCOL_VERSION`, `encodePowerShellWireArgs`, `inspectElevatedRuntime`, `createElevatedIpcClient` — protocol v2 elevated IPC requests (omitting `script` for `FilePath`), fail-closed SSE parsing (`1203`), and runtime inspection. |
| `js/fsAtomic.mjs` | `writeFileAtomicSync`, `writeFileAtomicAsync`, `writeJsonAtomicSync` — atomic temp-file writes with Windows rename retries. |
| `js/fsSafeDelete.mjs` | `deleteDirectorySafe`, `deleteDirectorySafeSync`, `emptyDirectoryReparseSafe`, `emptyDirectoryReparseSafeSync` — reparse-safe directory deletion and unlinking without traversing junctions or file symlinks. |
| `js/classicUiBundle.mjs` | `buildClassicUiBundle`, `createClassicUiBundleServer` — bundles relative browser ES modules into a single classic strict-mode script for Antigravity's `plugin://` scheme with allowed-root realpath checks. |
| `py/antigravity_common/` | `get_antigravity_app_data_dir`, `is_foreign_sidecar_data_dir`, `resolve_own_sidecar_data_dir`, `resolve_crb_data_dir`, `is_windows_reserved_name`, `validate_root_subfolder`, `read_crb_ram_root` — stdlib-only Python parity helpers for data dirs and CRB volume discovery. |
| `ui/sidecarClient.js` | `apiFetch`, `apiJson`, `apiPostJson` — sidecar HTTP helpers attaching parsed error payloads onto `err.data`. |
| `ui/themeSync.js` | `syncThemeScheme`, `observeThemeScheme` — `WeakMap`-scoped host theme synchronization for side-pane documents. |
| `ui/toast.js` | `createToastController` — floating toast notifications styled by `ui/components.css`. |
| `ui/twoClickArm.js` | `TwoClickArmController`, `createTwoClickButtonManager`, `getArmStyleVars` — keyed two-click arming with optional `now` clock injection. |
| `ui/themeTokens.css`, `ui/components.css` | Shared `--agy-*` base tokens (prepended to `styles.css`) and `.agy-confirm-*` / `.agy-toast` styles (appended after `styles.css` by `registerClassicUiRoutes`). |
| `ps/PsPrimitives.ps1` | `Format-NativeCommandArgument`, `Join-NativeCommandArgs`, `Get-AgyPropertyValue`, `Get-AgySha256Hex`, `Test-AgyWindowsReservedName`, `Get-AgyTestSanitizedUserKey` — zero-dependency pure-.NET helpers with zero `Add-Type` overhead. |
| `ps/SafeDelete.ps1` | `Initialize-AgySafeDeleteType`, `Remove-DirectoryReparseSafe`, `Clear-DirectoryContentsReparseSafe` — lazy `Add-Type` extended/long-path and reparse-safe deletion. |
| `ps/FileAtomic.ps1` | `Write-FileAtomicUtf8` — atomic UTF-8 no-BOM writes with retry semantics and `-EnsureParentDir`. |
| `ps/ProcessLiveness.ps1` | `Initialize-AgyProcessLivenessType`, `Get-AgyProcessLiveness` — lazy `Add-Type` Win32 process liveness and start-time checks. |
| `ps/VmMemoryWarmup.ps1` | `Initialize-AgyVmMemoryType`, Hyper-V Dynamic Memory detection, snapshot queries, and sibling-aware memory warm-up under `Local\Antigravity-VmWarmup`. |
| `ps/TestRamScratch.ps1` | `Enter-TestRamScratch`, `Exit-TestRamScratch`, `Get-AgyTestLocksSnapshot`, `Send-AgyCrbIpcNotify` — RAMDisk test scratch management with keep-on-failure TTL retention and PID-free pin locks. |
| `ps/Mirror-PluginFiles.ps1` | `Invoke-AgyPluginRegistration`, `Write-RegisteredSidecarManifest`, `Test-PluginRegisteredLayout`, `Sync-PluginBundleFiles`, `Sync-PluginMirror`, `Assert-SafePluginRoot` — plugin registration, `assets/*.png` mirroring, and layout validation. |
| `ps/Build-PluginRelease.ps1` | Deterministic release archive builder (`<id>-<tag>.zip` + `SHA256SUMS.txt`), bundling `assets/*.png` and required `shared/` runtimes. |
| `test/*.ps1`, `test/*.mjs`, `test/test_order.py` | `TestRunnerCore.ps1`, `ProcessCapture.ps1`, `TestSubstDrive.ps1`, `TestCliResolvers.ps1`, `TestAssertions.ps1`, `TestAssertPrimitives.ps1`, `TestOrder.ps1`, `TestPerfBudget.ps1`, `ReleaseSmokeCheck.ps1`, `Update-RepoSlocDoc.ps1`, `Invoke-RepoEncodingAndDocsCheck.ps1`, `Get-ChangelogReleaseNotes.ps1`, `Invoke-PluginLint.ps1`, `checkSyntax.mjs`, `headlessBrowser.mjs` (`browser.withPage`, `HOST_THEME_PALETTES`), `domSandbox.mjs`, `screenshotHarness.mjs`, `mockSidecarLoader.mjs`, `orderGuard.mjs`, `test_order.py`. |
| `.github/` | Composite actions (`verify`, `plugin-verify`), repo CI/release (`ci.yml`, `release.yml`), and reusable plugin CI/release (`plugin-ci.yml`, `plugin-release.yml`) with branch-aware `check_sloc` and `--notes-file` release bodies. |

Documentation, testing standards, and release history are maintained in [DOCS_STYLE.md](DOCS_STYLE.md), [TESTING_STANDARDS.md](TESTING_STANDARDS.md), and [CHANGELOG.md](CHANGELOG.md).

## Testing

Run the full local verification suite from Windows PowerShell 5.1 by default to validate encoding, PowerShell AST syntax, unit tests across all three runtimes, and browser UI integration:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Run-PluginCommonChecks.ps1
```

Lint execution via `test/Invoke-PluginLint.ps1` runs on GitHub Actions CI or via standalone manual invocation rather than inside local master runners. Routine local edits touching at most half of project modules may run targeted `-Only` selections for affected modules plus any affected `CiSafe = $false` suites (relying on CI for full `-CiOnly` and lint coverage), while edits above half of modules, shared runner or packaging changes, and release cutovers require the full parallel shuffled run. Pass `-MaxWorkers` to bound concurrency, `-Order` and `-OrderSeed` for deterministic test ordering or replay, `-NoRamTemp` to skip RAMDisk scratch redirection, `-QuietPass` to suppress verbose passing suite output, or `-JsonReport` to write a structured timing report (consumer runners may extend `-JsonReport` with additive case-level fields alongside the 14 standard suite fields). Reserve `-Sequential` strictly for failure triage or reproduction and `-CiOnly` for GitHub Actions CI.

## License

[MIT](LICENSE)
