# Codebase SLoC Summary (Antigravity-PluginCommon)

Measured directly from repository source, test, and documentation files via shared/test/Update-RepoSlocDoc.ps1 (or test/Update-RepoSlocDoc.ps1 in PluginCommon).

## Measurement Scope

- Included code languages: PowerShell (ps1, psm1, psd1), JavaScript/ESM (js, mjs), Python (py), C# (cs), HTML (html), CSS (css), and YAML (yml, yaml).
- Excluded paths and non-code assets: .git, dist, node_modules, Python caches, shared submodule in consumer repositories, SLoC.md itself, and non-code config/data/binary assets (json, toml, svg, png, LICENSE, .gitignore, .gitmodules).
- Comment stripping: PowerShell uses the PowerShell AST Parser tokenizer, Python uses stdlib tokenize.generate_tokens with a state-machine fallback, and JavaScript/ESM, C#, CSS, HTML, and YAML use deterministic character-level state machines (preserving string literals, template interpolations, regex literals, and YAML block scalars).
- Documentation metrics: physical lines and full-text word tokens across included Markdown files (excluding SLoC.md).

## Overview

| Category | Files | SLoC (with comments) | SLoC (without comments) | Lines | Words |
| :--- | ---: | ---: | ---: | ---: | ---: |
| Implementation | 42 | 15700 | 15542 | — | — |
| Tests | 14 | 8246 | 7961 | — | — |
| Documentation | 4 | — | — | 241 | 5949 |

## Per-Feature Breakdown

| Feature / Module | Implementation Files | Implementation SLoC (with comments) | Tests Files | Tests SLoC (with comments) |
| :--- | ---: | ---: | ---: | ---: |
| PowerShell Core, SafeDelete & Release Packaging | 5 | 1852 | 1 | 1040 |
| RAMDisk Scratch & VM Memory Warm-Up | 2 | 1779 | 2 | 1787 |
| Node.js Sidecar Bootstrap, IPC & Atomic I/O | 6 | 2800 | 1 | 2254 |
| Browser UI Toolkit & Theme Tokens | 4 | 352 | 1 | 731 |
| Python Common Package | 2 | 189 | 1 | 413 |
| Shared Test Runner, Browser Harness, SLoC & Gates | 17 | 7892 | 8 | 2021 |
| Lint Configs & Reusable CI/Release Workflows | 6 | 836 | 0 | 0 |
