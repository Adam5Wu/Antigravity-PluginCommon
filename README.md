# Antigravity-PluginCommon

Shared, dependency-free infrastructure, lint configurations, standards, and reusable GitHub Actions workflows for Google Antigravity plugin repositories.

## Overview

Antigravity-PluginCommon provides common PowerShell, Node.js, Python, and browser UI helpers used across Antigravity extension repositories. Each consumer plugin mounts this repository as a git submodule during development and continuous integration, while release packaging and local registration copy only the required runtime files so installed bundles keep zero git or submodule dependencies.

## Installation and Submodule Usage

Consumer repositories mount this repository at `shared` and configure recursive submodule checkouts in continuous integration. When working locally with worktrees, use recursive submodule flags or machine tooling helpers so submodules initialize and clean up automatically.

```powershell
git submodule add -b dev https://github.com/Adam5Wu/Antigravity-PluginCommon.git shared
```

Release archives built through the shared packager (`ps/Build-PluginRelease.ps1`) stream validated runtime entries directly into the distributable zip, exclude `TODO.md` by default, and bundle core shared runtime helpers (LICENSE, SafeDelete.ps1, Mirror-PluginFiles.ps1, JavaScript modules, and UI modules) so standalone installation works without git. Optional runtime files such as `ps/TestRamScratch.ps1` and `py/*.py` are excluded unless explicitly requested with the `-SharedInclude` parameter (or `shared_include` in `plugin-release.yml`), keeping Python runtime bundling decoupled from `has_python`.

## Layout

| Directory | Contents and Purpose |
| :--- | :--- |
| `ps/` | PowerShell 5.1 modules for reparse-safe deletion (SafeDelete.ps1), bundle mirroring and atomic manifest writing (Mirror-PluginFiles.ps1), deterministic release packaging (Build-PluginRelease.ps1), and RAMDisk test scratch management (TestRamScratch.ps1). |
| `js/` | Zero-dependency Node.js ESM helpers for sidecar SDK loading and lifecycle bootstrap (sidecarBootstrap.mjs), data directory resolution (dataDir.mjs), elevated IPC v2 requests (elevatedClient.mjs), reparse-safe file deletion (fsSafeDelete.mjs), and classic UI script bundling (classicUiBundle.mjs). |
| `py/antigravity_common/` | Standard-library Python helpers for Antigravity data directories, RAMDisk discovery, and user-key sanitization. |
| `ui/` | Browser ES modules for keyed two-click arming (twoClickArm.js), sidecar HTTP API requests (sidecarClient.js), and host theme synchronization (themeSync.js). |
| `test/` | Shared PowerShell test runner and CLI/order/budget modules (TestRunnerCore.ps1, TestCliResolvers.ps1, TestOrder.ps1, TestPerfBudget.ps1, Invoke-RepoEncodingAndDocsCheck.ps1, Invoke-PluginLint.ps1), JS syntax checker (checkSyntax.mjs), headless browser driver, mock sidecar loader, and test-order helpers. |
| `lint/` | Shared PSScriptAnalyzer, ESLint flat configuration, and Ruff lint settings. |
| `.github/workflows/` | Repository CI (ci.yml), tag-triggered release publishing (release.yml), and reusable plugin workflows (plugin-ci.yml, plugin-release.yml). |

## Shared Helpers and Workflows

- **UI Client and Theme Sync**: `ui/sidecarClient.js` exports apiFetch, apiJson, apiPostJson, and apiPost for sidecar HTTP calls, while `ui/themeSync.js` exports syncThemeScheme, observeThemeScheme, and initThemeSync with WeakMap-scoped per-document probes.
- **Classic UI Bundle Builder**: `js/classicUiBundle.mjs` exports buildClassicUiBundle and createClassicUiBundleServer using Node.js built-in modules to bundle relative browser ES modules into a single strict-mode classic script compatible with Antigravity's plugin scheme, enforcing allowed-root realpath containment and rejecting dynamic imports, circular dependencies, or unsupported syntax with file and line diagnostics.
- **Sidecar Bootstrap and Elevated IPC**: `js/sidecarBootstrap.mjs` provides loadSidecarSdk, constructSidecarApp, and an onServer lifecycle hook on createSidecarApp. `js/elevatedClient.mjs` emits protocolVersion 2 requests (omitting script on FilePath), aligns ELEVATED_EXIT_CODES, and fails closed with exit code 1203 on truncated SSE streams.
- **Registration Manifests**: `ps/Mirror-PluginFiles.ps1` provides Write-RegisteredSidecarManifest for atomic UTF-8 no-BOM sidecar manifest updates.
- **Reusable CI and Release Workflows**: `plugin-ci.yml` and `plugin-release.yml` accept `extra_forbidden_doc_tokens` for repository-specific docs hygiene rules, pass workflow inputs via step environment variables, invoke `shared/test/Invoke-PluginLint.ps1` and `shared/test/Invoke-RepoEncodingAndDocsCheck.ps1` with fallback support for older submodule pins, and upload browser failure artifacts. `plugin-release.yml` also accepts `shared_include` to forward explicit `-SharedInclude` entries to the packager.
- **Tag-Triggered Repository Release**: `.github/workflows/release.yml` triggers on semantic version tags, verifies matching headings in `CHANGELOG.md`, runs linters and CI verification checks, and publishes the GitHub release.

Documentation, testing standards, and release history are maintained in [DOCS_STYLE.md](DOCS_STYLE.md), [TESTING_STANDARDS.md](TESTING_STANDARDS.md), and [CHANGELOG.md](CHANGELOG.md).

## Testing

Run the full local verification suite from Windows PowerShell 5.1 by default to validate encoding, PowerShell AST syntax, unit tests across all three runtimes, browser UI integration, and available linters:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Run-PluginCommonChecks.ps1
```

Reserve `-CiOnly` for GitHub Actions CI (host-independent checks); locally, run the full suite in parallel by default across shuffle, reverse, and canonical orders (reserve `-Sequential` / `-Serial` strictly for failure triage or reproduction). Pass `-Order` and `-OrderSeed` for deterministic test ordering or replay, `-NoRamTemp` to skip RAMDisk scratch redirection, `-JsonReport` to write a structured timing report, or `-Only` to run selected sub-suites.

## License

[MIT](LICENSE)
