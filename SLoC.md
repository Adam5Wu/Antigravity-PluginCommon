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
| Implementation | 52 | 17706 | 17503 | — | — |
| Tests | 14 | 8769 | 8447 | — | — |
| Documentation | 4 | — | — | 262 | 6768 |

## Per-Feature Breakdown

| Feature / Module | Implementation Files | Implementation SLoC (with comments) | Tests Files | Tests SLoC (with comments) |
| :--- | ---: | ---: | ---: | ---: |
| PowerShell Core, SafeDelete & Release Packaging | 6 | 2477 | 1 | 1193 |
| RAMDisk Scratch & VM Memory Warm-Up | 2 | 1722 | 2 | 1761 |
| Node.js Sidecar Bootstrap, IPC & Atomic I/O | 6 | 2811 | 1 | 2595 |
| Browser UI Toolkit & Theme Tokens | 6 | 1011 | 1 | 731 |
| Python Common Package | 2 | 173 | 1 | 355 |
| Shared Test Runner, Browser Harness, SLoC & Gates | 22 | 8765 | 8 | 2134 |
| Lint Configs & Reusable CI/Release Workflows | 8 | 747 | 0 | 0 |
