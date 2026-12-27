# Antigravity-PluginCommon

Shared, dependency-free infrastructure, lint configurations, standards, and reusable GitHub Actions workflows for Google Antigravity plugin repositories.

## Overview

Antigravity-PluginCommon provides common PowerShell, Node.js, Python, and browser UI helpers used across Antigravity extension repositories. Each consumer plugin mounts this repository as a git submodule during development and continuous integration, while release packaging and local registration copy only the required runtime files so installed bundles keep zero git or submodule dependencies.

## Installation and Submodule Usage

Consumer repositories mount this repository at `shared` and configure recursive submodule checkouts in continuous integration. When working locally with worktrees, use the recursive submodule flags or the shared machine tooling helpers so submodules initialize and clean up automatically.

```powershell
git submodule add -b dev https://github.com/Adam5Wu/Antigravity-PluginCommon.git shared
```

Release archives built through the shared packager flatten runtime files from `shared` directly into the distributable zip, allowing standalone installation via each plugin's registration script without git installed.

## Layout

| Directory | Contents and Purpose |
| :--- | :--- |
| `ps/` | PowerShell 5.1 modules for reparse-safe deletion, bundle mirroring, deterministic release packaging, and test environment discovery. |
| `js/` | Zero-dependency Node.js ESM helpers for sidecar bootstrap, data directory resolution, elevated IPC requests, and reparse-safe file deletion. |
| `py/antigravity_common/` | Standard-library Python helpers for Antigravity data directories, RAMDisk discovery, and user-key sanitization. |
| `ui/` | Browser ES module controller (`twoClickArm.js`) for keyed two-click arming and countdown confirmation. |
| `test/` | Shared browser UI test driver, mock sidecar loader, and deterministic test-order helpers for JS and Python. |
| `lint/` | Shared PSScriptAnalyzer, ESLint flat configuration, and Ruff lint settings. |
| `.github/workflows/` | Repository self-CI (`ci.yml`) and reusable plugin CI and release workflows (`plugin-ci.yml`, `plugin-release.yml`). |

Documentation and test-runner contracts are defined in [DOCS_STYLE.md](DOCS_STYLE.md) and [TESTING_STANDARDS.md](TESTING_STANDARDS.md).

## Testing

Run the local verification suite from Windows PowerShell 5.1 to validate encoding, PowerShell AST syntax, unit tests across all three runtimes, and available linters:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Run-PluginCommonChecks.ps1
```

Pass `-CiOnly` for host-independent checks, `-Order` and `-OrderSeed` for deterministic test ordering or replay, `-NoRamTemp` to skip RAMDisk scratch redirection, `-JsonReport` to write a structured timing report, or `-Only` to run selected sub-suites.

## License

[MIT](LICENSE)
