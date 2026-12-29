# Changelog

All notable changes to Antigravity-PluginCommon are documented in this file.

## [Unreleased]

### Added
- Shared browser UI modules `ui/sidecarClient.js` (apiFetch, apiJson, apiPostJson, apiPost) and `ui/themeSync.js` (syncThemeScheme, observeThemeScheme, initThemeSync with WeakMap-scoped document probes).
- Classic UI module bundler `js/classicUiBundle.mjs` (buildClassicUiBundle, createClassicUiBundleServer) with allowed-root realpath containment, module transform diagnostics, plugin scheme guardrails, and cached per-module mtime tracking.
- Shared sidecar SDK and route helpers loadSidecarSdk, constructSidecarApp, readSidecarVersion (with configurable version prefix), injectSidecarVersion, registerClassicUiRoutes, and the onServer lifecycle hook in `js/sidecarBootstrap.mjs`.
- Shared atomic filesystem module `js/fsAtomic.mjs` (writeFileAtomicSync, writeFileAtomicAsync with Windows rename retries and async directory creation, and writeJsonAtomicSync) plus `ps/FileAtomic.ps1` (Write-FileAtomicUtf8 with retry loop and empty-string support).
- Shared Win32 process liveness module `ps/ProcessLiveness.ps1` (Get-AgyProcessLiveness, Get-AgyProcessStartFileTimeUtc) consolidating AgyNativeProc queries across plugins.
- Shared data directory ACL hardening helper hardenDataDirAcls in `js/dataDir.mjs` and non-throwing runtime inspector inspectElevatedRuntime in `js/elevatedClient.mjs`.
- Generalized CRB IPC notification helper Send-AgyCrbIpcNotify in `ps/TestRamScratch.ps1` alongside thin Send-AgyTestIpcNotify wrapper and exported user-key and root-subfolder helpers.
- Atomic sidecar manifest writer Write-RegisteredSidecarManifest in `ps/Mirror-PluginFiles.ps1`.
- Extracted RAMDisk test scratch core in `ps/TestRamScratch.ps1` and modular test helpers under `test/` (TestCliResolvers.ps1, TestOrder.ps1, TestPerfBudget.ps1, TestRunnerCore.ps1, Invoke-RepoEncodingAndDocsCheck.ps1, Invoke-PluginLint.ps1, and checkSyntax.mjs) with CPU and SMT worker detection, persistent PowerShell worker pool slots, per-slot module analysis cache seeding, and performance budget enforcement.
- Tag-triggered workflow `.github/workflows/release.yml` validating release tags against changelog headings, running CI checks and linters, and publishing GitHub releases.
- Explicit workflow inputs extra_forbidden_doc_tokens on `plugin-ci.yml` and `plugin-release.yml`, plus shared_include on `plugin-release.yml`.

### Changed
- Breaking: replaced CRB-specific error properties (trust, resolutionPlan, migrationPlan, state) on `ui/sidecarClient.js` apiJson errors with a domain-agnostic data property (`err.data`) targeting v2.0.0.
- Breaking: updated `js/elevatedClient.mjs` to emit IPC protocolVersion 2, omit the script field for FilePath requests, align ELEVATED_EXIT_CODES (including 1223 UAC_CANCELLED), delegate readRuntime through inspectElevatedRuntime, and fail closed with exit code 1203 when an SSE stream ends without an outcome or done event.
- Updated `js/sidecarBootstrap.mjs` createSidecarApp.start to support registerSignalHandlers opt-out and guarantee signal detachment, onShutdown/cleanup execution when onStart ran, and app stop/close cleanup on startup errors.
- Updated `ps/Build-PluginRelease.ps1` to exclude TODO.md by default, stream entries directly into ZipArchive without intermediate staging copies, unconditionally bundle `ps/FileAtomic.ps1` and `ps/ProcessLiveness.ps1` in release archives, and require explicit opt-in via SharedInclude for `ps/TestRamScratch.ps1` and `py/*.py` rather than bundling Python files automatically.
- Retired `ps/TestEnvResolvers.ps1` after splitting RAMDisk scratch helpers and test-only runner utilities into dedicated modules.
- Reconciled RAMDisk scratch lock handling in `ps/TestRamScratch.ps1` to preserve fixed-disk temp variables across re-entrant calls, handle file/attribute enumeration errors safely, use provider paths consistently, fail closed on invalid lock files, delegate to `ps/FileAtomic.ps1` and `ps/ProcessLiveness.ps1`, parameterize Resolve-AgyTestLowSpaceWarnPct defaults, and remove dead Test-AgyTestVerifiedProcessAlive.
- Updated `ps/Mirror-PluginFiles.ps1` Write-TextAtomicUtf8NoBom to delegate to `ps/FileAtomic.ps1`.
- Updated `test/TestPerfBudget.ps1` and `test/TestRunnerCore.ps1` to align parallel suite budget enforcement (local 60s and CI 45s ceilings with >85% utilization targets and `-CiOnly` gating), split PsUnitScratch into its own suite, cap CI worker concurrency, and avoid unnecessary stdin redirection.
- Updated `py/antigravity_common/data_dir.py` to enforce schemaVersion 1 and accept an optional drive_root_fn parameter in read_crb_ram_root.
- Updated `lint/eslint.config.mjs` with structuredClone, ResizeObserver, and getComputedStyle browser globals, and removed the contradictory PSAvoidGlobalVars configuration from `lint/PSScriptAnalyzerSettings.psd1`.
- Hardened `ci.yml`, `plugin-ci.yml`, and `plugin-release.yml` to scan `ps`, `test`, `tests`, and `lint`, include PSD1 files in PSScriptAnalyzer checks, pass workflow inputs via step environment variables, replace personal path literals with generic patterns, delegate linting and docs checks directly to shared scripts without drifted fallback blocks, and bring release verification to full CI parity.
- Updated `README.md` and `TESTING_STANDARDS.md` to reflect the split test modules, new UI and sidecar helpers, packaging guarantees, and workflow inputs.

### Fixed
- Hardened `ps/SafeDelete.ps1` ToExtendedPath, Assert-SafeDeleteTargetPath, and ClearChildrenInternal to support deep paths exceeding 260 characters without calling Path.GetFullPath on descendants, reject device-namespace prefixes, block dot and dot-dot segments even on extended paths, and enforce extended UNC share-root guards.
- Fixed `ps/Mirror-PluginFiles.ps1` Sync-PluginBundleFiles to prune uncopied optional files in a single pass after CopyMap and MirrorDirs finish populating expected paths.
- Fixed `test/Invoke-PluginLint.ps1` ConvertTo-TokenArray single-element array wrapping and stabilized eslint probe discovery.
- Hardened `test/headlessBrowser.mjs` against navigation rejections, WebSocket send exceptions, leftover user data directories on startup failure, duplicate wait/select helpers, and colliding failure artifact filenames, while adding an armedClass option to clickTwoClickArm.
- Updated `tests/Test-PluginCommonBrowser.mjs` to decode host loader URIs with fileURLToPath so paths containing spaces resolve cleanly.
- Fixed `test/test_order.py` duplicate configurator definitions, normalized test identifiers across file and module invocations, and applied ordering across multi-target suites.

---

## [1.0.0]

### Added
- Shared PowerShell helpers for reparse-safe deletion, plugin bundle mirroring, layout validation, and deterministic release packaging.
- Zero-dependency Node.js ESM helpers for Antigravity data directory resolution, sidecar bootstrap, elevated IPC requests, and reparse-safe filesystem cleanup.
- Standard-library Python package antigravity_common for Antigravity data directories, RAMDisk configuration lookup, and rootSubfolder validation.
- Shared browser controller `ui/twoClickArm.js`, headless Chromium CDP test driver, mock sidecar SDK loader, and deterministic test-order helpers for PowerShell, JavaScript, and Python.
- Shared PSScriptAnalyzer, ESLint, and Ruff lint configurations alongside documentation and testing standards (`DOCS_STYLE.md` and `TESTING_STANDARDS.md`).
- Repository CI (`ci.yml`) and reusable plugin CI and release workflows (`plugin-ci.yml`, `plugin-release.yml`).
