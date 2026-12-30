# Documentation Style Standard

This standard applies across `Antigravity-PluginCommon` and all Antigravity extension repositories.

## Required Repository Skeleton

| File | Standard Contract |
| :--- | :--- |
| `README.md` | Eight-section layout: Overview, Quick Start / Install (Release Zip and Git Submodule), Usage, Configuration / Env Vars, Testing, Troubleshooting, Uninstall, License. |
| `CHANGELOG.md` | Keep a Changelog format (`[Unreleased]`, `[X.Y.Z]`) with consistent entry phrasing and no raw commit hashes. |
| `LICENSE` | Repository license file, copied into installed plugin bundles by `Register-Plugin.ps1`. |
| `skills/<name>/SKILL.md` | Concise, agent-actionable guidance documenting the `ANTIGRAVITY_APP_DATA_DIR` resolution rule and linking to `README.md` instead of duplicating CLI blocks. |
| `docs/ARCHITECTURE.md` | Module map and data flow; no version numbers in section titles and no restated tunable constants in prose (link to source or config). |
| `docs/SECURITY.md` | Accurate trust boundaries (for example, Click-1 confirmation as informed consent and Windows UAC Click-2 as the OS security boundary; exact staging and multi-user ACL guarantees). |
| Provider Contracts | Elevated Execution publishes `docs/IPC.md`; Cached RAM Build publishes `docs/CONSUMER_CONTRACT.md`. |

## Conciseness and Hygiene Rules

- Keep inline code spans to at most 15 per 100 prose words.
- Use unnumbered second-level headings across all documentation (`README.md`, `SKILL.md`, and guides under docs).
- Avoid undefined project jargon, internal milestone tags, stale timing claims, or machine-specific user paths.
- Document runtime environment variables (`ANTIGRAVITY_APP_DATA_DIR`, `ANTIGRAVITY_EXECUTABLE_DATA_DIR` — explicitly stating whether the plugin honors or intentionally ignores it — `CACHED_RAM_BUILD_DATA_DIR`, and plugin-specific overrides) whenever default `~/.gemini` paths are mentioned.
- Never place relative Markdown links in `README.md`, docs, or skills files pointing to repository files omitted from release archives or installed plugin bundles; reference omitted paths with inline code spans or upstream GitHub URLs instead.
- Format `sidecar://...` URLs as backtick-escaped inline code in consumer `README.md` files so they render cleanly on GitHub and in local viewers, reserving clickable Markdown links for `SKILL.md` files and local machine documentation.
- Keep `README.md` installation instructions accurate for both standalone release zip archives and recursive submodule git checkouts.
- Store reproducible screenshot capture scripts, deterministic mock JSON fixtures, and reproduction guides under `scripts/screenshots/` (capturing bare panel webview content with zero-mutation `--check` or `-Check` dry-run modes wired into `ScreenshotCheck`, and excluded from release archives and installed plugin bundles).
