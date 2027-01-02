"""Shared stdlib-only Antigravity plugin helpers."""

from .data_dir import (
    get_antigravity_app_data_dir,
    is_foreign_sidecar_data_dir,
    is_windows_reserved_name,
    read_crb_ram_root,
    resolve_crb_data_dir,
    resolve_own_sidecar_data_dir,
    validate_root_subfolder,
)

__all__ = [
    "get_antigravity_app_data_dir",
    "is_foreign_sidecar_data_dir",
    "is_windows_reserved_name",
    "read_crb_ram_root",
    "resolve_crb_data_dir",
    "resolve_own_sidecar_data_dir",
    "validate_root_subfolder",
]
