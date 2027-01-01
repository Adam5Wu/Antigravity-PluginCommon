# Documentation Style Standard

This standard applies across `Antigravity-PluginCommon` and all Antigravity extension repositories.

## Required Repository Skeleton

| File | Standard Contract |
| :--- | :--- |
| `README.md` | Seven-section end-user layout: Overview, Quick Start / Install (standalone Release Zip plus an inline-code or GitHub-URL pointer to `DEVELOPMENT.md`), Usage, Configuration / Env Vars, Troubleshooting, Uninstall, License. Must not contain a Testing section. |
| `DEVELOPMENT.md` | Repo-only contributor guide (excluded from release archives and installed plugin bundles) with three standard sections: Setup & Dev Registration, Testing (linking relatively to `shared/TESTING_STANDARDS.md` and documenting `-Only` suites and groups), and Screenshots & Docs Hygiene. |
| `CHANGELOG.md` | Keep a Changelog format (`[Unreleased]`, `[X.Y.Z]`) with consistent entry phrasing and no raw commit hashes. |
| `LICENSE` | Repository license file, copied into installed plugin bundles by `Register-Plugin.ps1`. |
| `skills/<name>/SKILL.md` | Strictly production agent guidance (no testing, packaging, or repo-development references) documenting the `ANTIGRAVITY_APP_DATA_DIR` resolution rule and linking to `README.md` instead of duplicating CLI blocks. |
| `docs/ARCHITECTURE.md` | Runtime module map and data flow; no version numbers in section titles, no CI or test-runner guides (keep those in `DEVELOPMENT.md`), and no restated tunable constants in prose. |
| `docs/SECURITY.md` | Accurate trust boundaries, staging rules, and multi-user ACL guarantees. |
| Provider Contracts | Provider plugins publish machine-readable or Markdown consumer contracts under `docs/`. |

## Conciseness and Hygiene Rules

- Keep inline code spans to at most 15 per 100 prose words.
- Use unnumbered second-level headings across all documentation (`README.md`, `DEVELOPMENT.md`, `SKILL.md`, and guides under docs).
- Avoid undefined project jargon, internal milestone tags, stale timing claims, or machine-specific user paths.
- Document runtime environment variables (`ANTIGRAVITY_APP_DATA_DIR`, `ANTIGRAVITY_EXECUTABLE_DATA_DIR` — explicitly stating whether the plugin honors or intentionally ignores it — `CACHED_RAM_BUILD_DATA_DIR`, and plugin-specific overrides) whenever default `~/.gemini` paths are mentioned; keep test-only overrides in `DEVELOPMENT.md`.
- Never place relative Markdown links in `README.md`, docs, or skills files pointing to repository files omitted from release archives or installed plugin bundles; reference omitted paths with inline code spans or upstream GitHub URLs instead.
- Format `sidecar://...` URLs as backtick-escaped inline code in consumer `README.md` files so they render cleanly on GitHub and in local viewers, reserving clickable Markdown links for `SKILL.md` files and local machine documentation.
- Keep `README.md` installation instructions focused on standalone release zip archives, and document recursive submodule git checkouts, `-LinkSource` registration, testing, and screenshot workflows in `DEVELOPMENT.md`.
- Store reproducible screenshot capture scripts, deterministic mock JSON fixtures, and reproduction guides under `scripts/screenshots/` (capturing bare panel webview content with zero-mutation `--check` or `-Check` dry-run modes wired into `ScreenshotCheck`, and excluded from release archives and installed plugin bundles).
