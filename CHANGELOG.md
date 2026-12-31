# Changelog

All notable changes to Antigravity-PluginCommon are documented in this file.

## [Unreleased]

### Added
- Shared tokenizer-backed SLoC summary generator and drift checker `test/Update-RepoSlocDoc.ps1` (covering PowerShell AST parsing, Python stdlib tokenize with fallback, and deterministic state machines for JavaScript/ESM, C#, CSS, HTML, and YAML, worktree-safe repository resolution, `-Check` and `-PassThru` modes, and 100% disjoint per-feature coverage) alongside `tests/Test-PluginCommonSloc.ps1`.
- Keep-on-failure RAMDisk test scratch retention in `ps/TestRamScratch.ps1` (`Exit-TestRamScratch -Failed`, disk-full and symlink-resilient `.crb-retained.json` metadata with 10-minute sidecar-managed TTL, `LastWriteTimeUtc` refresh before lock removal, and `-AlwaysClean` / `AGY_TEST_ALWAYS_CLEAN=1` immediate wipe opt-out).
- First-class PID-free `kind=pin` lock validation and fail-closed `GetAttributes` target probing (with optional `-UserTestsDir` stale current-user pin detection and StrictMode-safe `Pinned` / `PinnedAt` properties on all lock objects) in `ps/TestRamScratch.ps1` `Get-AgyTestLocksSnapshot`.
- `BrowserPage.addInitScript` (CDP Page.addScriptToEvaluateOnNewDocument) in `test/headlessBrowser.mjs` and optional `beforeGoto` callback in `test/screenshotHarness.mjs` capturePanelThemes for deterministic pre-navigation clock freezing.
- Scratch-lifecycle integration suite `tests/Test-PluginCommonRunnerScratch.ps1` covering `Invoke-AgyTestSuiteMatrix` keep-on-failure retention, uncaught-exception handling, `QuietPass` retention notices, and `-AlwaysClean` / `AGY_TEST_ALWAYS_CLEAN=1` immediate cleanup.
- Unified Hyper-V memory warm-up helper `ps/VmMemoryWarmup.ps1`, proportional commit-aware RAMDisk test scratch sizing and low-commit fallback in `ps/TestRamScratch.ps1`, crash-safe cross-repo test-run queueing and commit-gated browser dispatch in `test/TestRunnerCore.ps1`, and cache-capped Chromium launch flags in `test/headlessBrowser.mjs`.
- Shared side-pane theme tokens stylesheet `ui/themeTokens.css` mapping host CSS custom properties, light and dark semantic defaults, typography, radii, and utility classes.
- Zero-dependency screenshot capture and side-by-side canvas composition harness `test/screenshotHarness.mjs` (parseScreenshotArgs, capturePanelThemes, composeSideBySidePng, assertValidPngBuffer) plus calibrated `HOST_THEME_PALETTES` in `test/headlessBrowser.mjs`.
- Shared PowerShell test assertion and fail-closed ordered execution module `test/TestAssertions.ps1` (Initialize-TestSuiteState, Assert-True, Assert-Equal, Assert-Throws, Register-TestCase, Invoke-TestCase, Invoke-RegisteredTestCases, Complete-TestSuite) adopted across all PluginCommon PowerShell suites.
- Scoped browser page lifecycle helper browser.withPage in `test/headlessBrowser.mjs` with automatic failure-artifact capture and cleanup.
- Optional clock-injection parameter on TwoClickArmController in `ui/twoClickArm.js` for deterministic fake-clock tests without real timer sleeps.
- Shared ESLint discovery, Python module candidate discovery, and native argument quoting helpers in `test/TestCliResolvers.ps1`.
- Explicit concurrency parameter on `tests/Run-PluginCommonChecks.ps1` and explicit Node opt-in across script types in `test/TestRunnerCore.ps1`.
- Unconditional JsonPayload return property on Write-PerfBudgetSummary in `test/TestPerfBudget.ps1` and removal of dead tracker helpers.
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
- Shared PowerShell helpers for reparse-safe deletion, plugin bundle mirroring, layout validation, and deterministic release packaging.
- Zero-dependency Node.js ESM helpers for Antigravity data directory resolution, sidecar bootstrap, elevated IPC requests, and reparse-safe filesystem cleanup.
- Standard-library Python package antigravity_common for Antigravity data directories, RAMDisk configuration lookup, and rootSubfolder validation.
- Shared browser controller `ui/twoClickArm.js`, headless Chromium CDP test driver, mock sidecar SDK loader, and deterministic test-order helpers for PowerShell, JavaScript, and Python.
- Shared PSScriptAnalyzer, ESLint, and Ruff lint configurations alongside documentation and testing standards (`DOCS_STYLE.md` and `TESTING_STANDARDS.md`).
- Repository CI (`ci.yml`) and reusable plugin CI and release workflows (`plugin-ci.yml`, `plugin-release.yml`).

### Changed
- Upgraded GitHub Actions workflow dependencies (`actions/checkout`, `actions/setup-node`, `actions/setup-python`, and `actions/upload-artifact`) to native Node 24 v7 across `ci.yml`, `release.yml`, `plugin-ci.yml`, and `plugin-release.yml`.
- Upgraded the automatic ESLint installer in `test/Invoke-PluginLint.ps1` from ESLint 9 to ESLint 10 to remove deprecated package warnings on Node 24 CI runners.
- Updated `test/TestRunnerCore.ps1` (`Invoke-AgyTestSuiteMatrix`) to track completion and first failing exit codes across exceptions, splat `-Failed`, `-ExitCode`, `-AlwaysClean`, and `-Quiet` parameters onto `Exit-TestRamScratch`, preserve failure retention notices under `-QuietPass`, and honor `AGY_TEST_ALWAYS_CLEAN=1`; forwarded `-AlwaysClean` in `tests/Run-PluginCommonChecks.ps1` (`PsUnitRunnerScratch` and `PsUnitSloc` suites added).
- Retired `Invoke-AgyTestOrphanGc` from `ps/TestRamScratch.ps1` (deferring expired scratch reaping solely to the Cached RAM Build sidecar timer and manual cleanup), updated `tests/Test-PluginCommonScratch.ps1` for retention and pin-lock cases, and documented the new scratch, browser hook, and SLoC standards in `TESTING_STANDARDS.md`.
- Updated `js/sidecarBootstrap.mjs` registerClassicUiRoutes to prepend `ui/themeTokens.css` into styles.css responses without exposing extra routes and fold its mtime into the asset cache-busting query string, and updated `ps/Build-PluginRelease.ps1` to bundle ui/*.css files unconditionally in standalone release archives.
- Extended `test/headlessBrowser.mjs` BrowserPage with deviceScaleFactor support on setViewport, host-faithful setTheme, scrollContainerSelector-aware full-page capturePng, and palette-backed assertThemeAndApiContract defaults.
- Extended `test/Invoke-RepoEncodingAndDocsCheck.ps1` with a `sidecar:` URI skip and a `-CheckRelativeLinksOnly` bundle gate enforcing strict root containment, rooted-path rejection, and optional UTF-8 BOM stripping on Markdown files.
- Updated `lint/eslint.config.mjs` to include the Image browser global and add screenshotHarness.mjs and consumer scripts/screenshots/*.mjs files to default browserTestFiles.
- Updated `README.md`, `DOCS_STYLE.md`, and `TESTING_STANDARDS.md` to document shared theme tokens, screenshot capture standards, bundle-link gating, dynamic RAMDisk headroom sync, and fleet documentation rules.
- Standardized GitHub-only linting by removing the local Lint sub-suite from `tests/Run-PluginCommonChecks.ps1`, migrating `ci.yml` to invoke `test/Invoke-PluginLint.ps1` directly, and hardening package tool installs in `test/Invoke-PluginLint.ps1` against Windows PowerShell 5.1 stderr errors.
- Updated `test/TestRunnerCore.ps1` to pre-order equal-weight parallel suites before weight-descending dispatch, gate once-per-run environment probing with restoration in finally, and reuse Get-OrderCasePropertyValue.
- Updated `TESTING_STANDARDS.md` and `README.md` to codify GitHub-only linting, the targeted local testing policy (at most half of modules plus affected non-CI-safe suites), aligned runner flags, shared assertion helpers, browser.withPage, clock injection, and Elevated Execution's dual-granularity JSON report schema.
- Breaking: replaced CRB-specific error properties (trust, resolutionPlan, migrationPlan, state) on `ui/sidecarClient.js` apiJson errors with a domain-agnostic data property (`err.data`) for v1.0.0.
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
- Fixed single-quote escaping on hung PID file paths in `tests/Test-PluginCommonRunnerTimeout.ps1` and expanded unit and regression coverage across PowerShell, JavaScript, and browser UI suites (equal-weight ordering and env propagation, module cache slots, stdin redirection gating, gated env probing, single-suite StrictMode filtering, fsSafeDelete, TwoClickArmController clock injection, browser.withPage, perf-budget boundaries, CiOnly filtering, and guarded PSScriptAnalyzer probes).
- Fixed `test/test_order.py` duplicate configurator definitions, normalized test identifiers across file and module invocations, and applied ordering across multi-target suites.
