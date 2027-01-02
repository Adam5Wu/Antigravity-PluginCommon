# Documentation Style Standard

This standard applies across `Antigravity-PluginCommon` and all Antigravity consumer plugin repositories.

## Required Repository Skeleton

Consumer plugin repositories (containing `plugin.json`) must follow the layout below. `Antigravity-PluginCommon` is a shared library repository with its own layout (`Overview`, `Installation and Submodule Usage`, `Layout`, `Shared Helpers and Workflows`, `Testing`, `License`).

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

- Keep inline code spans to at most 15 per 100 prose words (Markdown table rows are exempt from this density limit).
- Use unnumbered second- and third-level headings (`##` and `###`) across all documentation (`README.md`, `DEVELOPMENT.md`, `SKILL.md`, and guides under `docs/`).
- Avoid undefined project jargon, internal milestone tags, stale timing claims, or machine-specific user paths.
- Document end-user runtime environment variables (`ANTIGRAVITY_APP_DATA_DIR` and `ANTIGRAVITY_EXECUTABLE_DATA_DIR`, explicitly stating whether the plugin honors it while ignoring foreign `sidecar_data/<other-plugin>` paths or intentionally ignores it) whenever default `~/.gemini` paths are mentioned; keep `CACHED_RAM_BUILD_DATA_DIR` and plugin-specific test overrides (such as `ZWAPPS_SCANNER_DATA_DIR`) strictly in `DEVELOPMENT.md`.
- Never place relative Markdown links in `README.md`, docs, or skills files pointing to repository files omitted from release archives or installed plugin bundles; reference omitted paths with inline code spans or upstream GitHub URLs instead.
- Format `sidecar://...` URLs as backtick-escaped inline code in consumer `README.md` files so they render cleanly on GitHub and in local viewers, reserving clickable Markdown links for `SKILL.md` files and local machine documentation.
- Keep `README.md` installation instructions focused on standalone release zip archives, and document recursive submodule git checkouts, `-LinkSource` registration, testing, and screenshot workflows in `DEVELOPMENT.md`.
- Ship `assets/*.png` screenshots referenced by `README.md` in release archives and installed plugin bundles, validating both Markdown links and HTML `img`/`source` `src` and `srcset` attributes across repo and bundle checks; keep `scripts/screenshots/` capture scripts and mock fixtures repo-only (wired into `ScreenshotCheck` with zero-mutation `--check` or `-Check` dry runs).
- Keep `dev` and feature branches permissive while enforcing release readiness (`SLoC.md` freshness, dated `CHANGELOG.md` without `[Unreleased]`, and `@vX.Y.Z` reusable workflow pins) automatically on `main`, PRs targeting `main`, `v*` tags, or explicit `-ReleaseReady` runs.
