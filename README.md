# Antigravity-PluginCommon

Shared, dependency-free infrastructure, lint rules, documentation/testing standards, and reusable GitHub Actions workflows for Google Antigravity plugin repositories (`Adam5Wu/Antigravity-*`).

## Overview

`Antigravity-PluginCommon` is mounted as the `shared/` git submodule inside Antigravity plugin repositories during development and CI, and flattened selectively into standalone plugin release archives and installed bundles so plugins retain zero runtime git or submodule dependencies.

## License

[MIT](LICENSE)
