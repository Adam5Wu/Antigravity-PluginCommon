"""Pure-Python Antigravity data directory, CRB lookup, and rootSubfolder helpers."""

from __future__ import annotations

import json
import os
import re
from collections.abc import Callable, Mapping
from pathlib import Path

_WIN_RESERVED_RE = re.compile(r"^(con|prn|aux|nul|com[1-9]|lpt[1-9])$", re.IGNORECASE)
_RESERVED_RAMROOT_DIRS_RE = re.compile(r"^(builds|cache|temp|plugins|tests)$", re.IGNORECASE)
_DRIVE_LETTER_RE = re.compile(r"^[A-Za-z]$")
_USER_UNSAFE_RE = re.compile(r"[^a-z0-9._-]+")
_SID_RID_RE = re.compile(r"-(\d+)$")
_INVALID_WIN_CHARS_RE = re.compile(r'[\x00-\x1f<>:"|?*]')


def _get_env_mapping(env: Mapping[str, str] | None) -> Mapping[str, str]:
    return os.environ if env is None else env


def get_antigravity_app_data_dir(env: Mapping[str, str] | None = None) -> Path:
    """Resolve the Antigravity application data root directory."""
    env_map = _get_env_mapping(env)
    override = (env_map.get("ANTIGRAVITY_APP_DATA_DIR") or "").strip()
    if override:
        return Path(os.path.abspath(override))
    return Path.home() / ".gemini" / "antigravity"


def resolve_own_sidecar_data_dir(
    plugin_id: str,
    sidecar_name: str,
    env: Mapping[str, str] | None = None,
) -> Path:
    if not isinstance(plugin_id, str) or not plugin_id.strip():
        raise ValueError("plugin_id is required.")
    if not isinstance(sidecar_name, str) or not sidecar_name.strip():
        raise ValueError("sidecar_name is required.")
    env_map = _get_env_mapping(env)
    exe_data_dir = (env_map.get("ANTIGRAVITY_EXECUTABLE_DATA_DIR") or "").strip()
    if exe_data_dir:
        return Path(os.path.abspath(exe_data_dir))
    return (
        get_antigravity_app_data_dir(env=env_map)
        / "sidecar_data"
        / plugin_id.strip()
        / sidecar_name.strip()
        / "data"
    )


def resolve_crb_data_dir(
    override_dir: str | Path | None = None,
    env: Mapping[str, str] | None = None,
) -> Path:
    if override_dir is not None:
        explicit = str(override_dir).strip()
        if explicit:
            return Path(os.path.abspath(explicit))

    env_map = _get_env_mapping(env)
    # Test-harness-only override; NEVER reads ANTIGRAVITY_EXECUTABLE_DATA_DIR.
    env_override = (env_map.get("CACHED_RAM_BUILD_DATA_DIR") or "").strip()
    if env_override:
        return Path(os.path.abspath(env_override))
    return (
        get_antigravity_app_data_dir(env=env_map)
        / "sidecar_data"
        / "cached-ram-build"
        / "manager"
        / "data"
    )


def is_windows_reserved_name(name: str) -> bool:
    """Return True if the path segment stem is a Windows reserved device name."""
    if not isinstance(name, str):
        return False
    trimmed = name.strip()
    if not trimmed:
        return False
    stem = trimmed.split(".", 1)[0]
    return bool(_WIN_RESERVED_RE.match(stem))


def validate_root_subfolder(raw: str | None) -> str:
    if raw is None or raw == "":
        return ""
    if not isinstance(raw, str):
        raise ValueError("rootSubfolder must be a string.")
    if any(ch.isspace() for ch in raw):
        raise ValueError(f"Invalid rootSubfolder '{raw}': whitespace is not allowed.")
    if ":" in raw:
        raise ValueError(f"Invalid rootSubfolder '{raw}': drive letters and colons are not allowed.")
    if raw.startswith(("\\", "/")) or raw.endswith(("\\", "/")):
        raise ValueError(
            f"Invalid rootSubfolder '{raw}': leading/trailing slashes and UNC paths are not allowed."
        )

    norm = raw.replace("/", "\\")
    if "\\\\" in norm:
        raise ValueError(f"Invalid rootSubfolder '{raw}': empty path segments are not allowed.")

    segments = norm.split("\\")
    if _RESERVED_RAMROOT_DIRS_RE.match(segments[0]):
        raise ValueError(
            f"Invalid rootSubfolder '{raw}': '{segments[0]}' is a reserved top-level RAMDisk folder name."
        )

    for seg in segments:
        if not seg or all(ch == "." for ch in seg):
            raise ValueError(
                f"Invalid rootSubfolder '{raw}': empty, '.', '..', or dot-only segments are not allowed."
            )
        if _INVALID_WIN_CHARS_RE.search(seg) or seg.endswith("."):
            raise ValueError(f"Invalid rootSubfolder '{raw}': invalid Windows path characters.")
        if is_windows_reserved_name(seg):
            raise ValueError(
                f"Invalid rootSubfolder '{raw}': Windows reserved device name '{seg}' is not allowed."
            )

    return "\\".join(segments)


def sanitize_crb_user_key(username: str | None = None, user_sid: str = "") -> str:
    """Compute the canonical per-user CRB RAMDisk scratch/temp folder key (`<user>_<rid>`)."""
    raw_user = "" if username is None else str(username).strip().lower()
    safe_user = _USER_UNSAFE_RE.sub("_", raw_user).strip("._")
    if not safe_user or all(ch == "." for ch in safe_user):
        safe_user = "user"
    if is_windows_reserved_name(safe_user):
        safe_user = f"u_{safe_user}"

    sid_str = "" if user_sid is None else str(user_sid).strip()
    sid_match = _SID_RID_RE.search(sid_str)
    rid = sid_match.group(1) if sid_match else "0"
    return f"{safe_user}_{rid}"


def read_crb_ram_root(
    data_dir: str | Path | None = None,
    env: Mapping[str, str] | None = None,
    drive_root_fn: Callable[[str], str | Path] | None = None,
) -> Path | None:
    """Read active CRB config.json (requiring schemaVersion == 1) and return the RAMDisk root path."""
    cfg_path = resolve_crb_data_dir(override_dir=data_dir, env=env) / "config.json"
    if not cfg_path.is_file():
        return None
    try:
        cfg = json.loads(cfg_path.read_text(encoding="utf-8-sig"))
    except (OSError, ValueError, TypeError):
        return None

    if not isinstance(cfg, dict):
        return None
    schema_ver = cfg.get("schemaVersion")
    if type(schema_ver) is not int or schema_ver != 1:
        return None
    if cfg.get("state") != "active" or cfg.get("pendingJob") is not None:
        return None

    vol = cfg.get("volume")
    if not isinstance(vol, dict):
        return None
    drive_letter = vol.get("driveLetter")
    if not isinstance(drive_letter, str) or not _DRIVE_LETTER_RE.match(drive_letter.strip()):
        return None
    drive_upper = drive_letter.strip().upper()
    if drive_upper == "C":
        return None

    build = cfg.get("build")
    if build is None:
        build = {}
    if not isinstance(build, dict):
        return None
    raw_sub = build.get("rootSubfolder")
    if raw_sub is not None and not isinstance(raw_sub, str):
        return None
    try:
        sub = validate_root_subfolder(raw_sub)
    except ValueError:
        return None

    if drive_root_fn is not None:
        try:
            custom_root = drive_root_fn(drive_upper)
        except Exception:
            return None
        if not custom_root:
            return None
        base = Path(custom_root)
    else:
        base = Path(f"{drive_upper}:\\")

    if not sub:
        return base
    return base.joinpath(*sub.split("\\"))
