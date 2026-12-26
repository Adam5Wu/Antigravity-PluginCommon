# Antigravity-PluginCommon

Shared, dependency-free infrastructure, lint configurations, standards, and reusable GitHub Actions workflows for Google Antigravity plugin repositories.

## Overview

`Antigravity-PluginCommon` is mounted as the `shared/` git submodule inside Antigravity plugin repositories during development and CI, and flattened selectively into standalone plugin release archives and installed bundles so plugins keep zero runtime git or submodule dependencies.

## Layout

- `ps/`: PowerShell 5.1 shared modules (`SafeDelete.ps1`, `Mirror-PluginFiles.ps1`, `Build-PluginRelease.ps1`, `TestEnvResolvers.ps1`).
- `js/`: Dependency-free Node.js ESM helpers (`sidecarBootstrap.mjs`, `dataDir.mjs`, `elevatedClient.mjs`, `fsSafeDelete.mjs`).
- `py/antigravity_common/`: Stdlib-only Python package (`data_dir.py`).
- `ui/`: Pure browser ES module helpers (`twoClickArm.js`).
- `lint/`: Shared `PSScriptAnalyzerSettings.psd1`, `eslint.config.mjs`, and `ruff.toml`.
- `.github/workflows/`: Self-CI (`ci.yml`) and reusable `plugin-ci.yml` / `plugin-release.yml` workflows.
- `DOCS_STYLE.md` and `TESTING_STANDARDS.md`: Cross-repository documentation and test runner contracts.

## Testing

Run the local verification runner on Windows PowerShell 5.1:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Run-PluginCommonChecks.ps1
```

Pass `-CiOnly` for host-independent checks, `-JsonReport <path>` for structured timings, or `-Only <suite>` to target specific suites.

## License

[MIT](LICENSE)
