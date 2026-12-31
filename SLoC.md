# Codebase SLoC Summary (Antigravity-PluginCommon)

Measured directly from repository source, test, and documentation files via Update-RepoSlocDoc.ps1.

## Measurement Scope

- Included code languages: PowerShell (ps1, psm1, psd1), JavaScript/ESM (js, mjs), Python (py), C# (cs), HTML (html), CSS (css), and YAML (yml, yaml).
- Excluded paths and non-code assets: .git, dist, node_modules, Python caches, shared submodule when includeShared is false, configured excludePaths, SLoC.md itself, and non-code config/data/binary assets (json, toml, svg, png, LICENSE, .gitignore, .gitmodules).
- Comment stripping: PowerShell uses the PowerShell AST Parser tokenizer, Python uses stdlib tokenize.generate_tokens with a state-machine fallback, and JavaScript/ESM, C#, CSS, HTML, and YAML use deterministic character-level state machines (preserving string literals, template interpolations, regex literals, and YAML block scalars).
- Documentation metrics: physical lines and full-text word tokens across included Markdown files (excluding SLoC.md).

## Overview

| Category | Files | SLoC (with comments) | SLoC (without comments) | Lines | Words |
| :--- | ---: | ---: | ---: | ---: | ---: |
| Implementation | 42 | 15694 | 15536 | — | — |
| Tests | 14 | 8374 | 8082 | — | — |
| Documentation | 4 | — | — | 254 | 6280 |

## Per-Feature Breakdown

| Feature / Module | Implementation Files | Implementation SLoC (with comments) | Tests Files | Tests SLoC (with comments) |
| :--- | ---: | ---: | ---: | ---: |
| PowerShell Core, SafeDelete & Release Packaging | 5 | 1844 | 1 | 1061 |
| RAMDisk Scratch & VM Memory Warm-Up | 2 | 1772 | 2 | 1779 |
| Node.js Sidecar Bootstrap, IPC & Atomic I/O | 6 | 2800 | 1 | 2254 |
| Browser UI Toolkit & Theme Tokens | 4 | 352 | 1 | 731 |
| Python Common Package | 2 | 189 | 1 | 413 |
| Shared Test Runner, Browser Harness, SLoC & Gates | 17 | 7886 | 8 | 2136 |
| Lint Configs & Reusable CI/Release Workflows | 6 | 851 | 0 | 0 |
