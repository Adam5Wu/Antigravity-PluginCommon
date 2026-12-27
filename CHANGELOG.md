# Changelog

All notable changes to Antigravity-PluginCommon are documented in this file.

## [Unreleased]

### Added
- Shared browser UI modules `ui/sidecarClient.js` (apiFetch, apiJson, apiPostJson, apiPost) and `ui/themeSync.js` (syncThemeScheme, observeThemeScheme, initThemeSync with WeakMap-scoped document probes).
- Shared sidecar SDK helpers loadSidecarSdk, constructSidecarApp, and the onServer lifecycle hook in `js/sidecarBootstrap.mjs`.
- Atomic sidecar manifest writer Write-RegisteredSidecarManifest in `ps/Mirror-PluginFiles.ps1`.
- Extracted RAMDisk test scratch core in `ps/TestRamScratch.ps1` and modular test helpers under `test/` (TestCliResolvers.ps1, TestOrder.ps1, TestPerfBudget.ps1, TestRunnerCore.ps1, Invoke-RepoEncodingAndDocsCheck.ps1, Invoke-PluginLint.ps1, and checkSyntax.mjs).
- Tag-triggered workflow `.github/workflows/release.yml` validating release tags against changelog headings, running CI checks and linters, and publishing GitHub releases.
- Explicit workflow inputs extra_forbidden_doc_tokens on `plugin-ci.yml` and `plugin-release.yml`, plus shared_include on `plugin-release.yml`.

### Changed
- Updated `js/elevatedClient.mjs` to emit IPC protocolVersion 2, omit the script field for FilePath requests, align ELEVATED_EXIT_CODES (including 1223 UAC_CANCELLED), and fail closed with exit code 1203 when an SSE stream ends without an outcome or done event.
- Updated `ps/Build-PluginRelease.ps1` to exclude TODO.md by default, stream entries directly into ZipArchive without intermediate staging copies, and require explicit opt-in via SharedInclude for `ps/TestRamScratch.ps1` and `py/*.py` rather than bundling Python files automatically.
- Retired `ps/TestEnvResolvers.ps1` after splitting RAMDisk scratch helpers and test-only runner utilities into dedicated modules.
- Reconciled RAMDisk scratch lock handling in `ps/TestRamScratch.ps1` to preserve fixed-disk temp variables across re-entrant calls, handle file/attribute enumeration errors safely, use provider paths consistently, and fail closed on invalid lock files.
- Updated `py/antigravity_common/data_dir.py` to enforce schemaVersion 1 and accept an optional drive_root_fn parameter in read_crb_ram_root.
- Updated `lint/eslint.config.mjs` with structuredClone, ResizeObserver, and getComputedStyle browser globals, and removed the contradictory PSAvoidGlobalVars configuration from `lint/PSScriptAnalyzerSettings.psd1`.
- Hardened `ci.yml`, `plugin-ci.yml`, and `plugin-release.yml` to scan `ps`, `test`, `tests`, and `lint`, include PSD1 files in PSScriptAnalyzer checks, pass workflow inputs via step environment variables, replace personal path literals with generic patterns, delegate linting and docs checks to shared scripts with fallback support, and bring release verification to full CI parity.
- Updated `README.md` and `TESTING_STANDARDS.md` to reflect the split test modules, new UI and sidecar helpers, and workflow inputs.

### Fixed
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
