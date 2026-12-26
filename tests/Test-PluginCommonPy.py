"""Unit and parity tests for antigravity_common.data_dir."""

from __future__ import annotations

import json
import sys
import tempfile
import unittest
from pathlib import Path

PY_ROOT = Path(__file__).resolve().parent.parent / "py"
if str(PY_ROOT) not in sys.path:
    sys.path.insert(0, str(PY_ROOT))

from antigravity_common import (  # noqa: E402
    get_antigravity_app_data_dir,
    is_windows_reserved_name,
    read_crb_ram_root,
    resolve_crb_data_dir,
    resolve_own_sidecar_data_dir,
    sanitize_crb_user_key,
    validate_root_subfolder,
)


class TestDataDirParity(unittest.TestCase):
    def test_app_and_sidecar_dirs(self) -> None:
        default_app = get_antigravity_app_data_dir(env={})
        self.assertEqual(default_app, Path.home() / ".gemini" / "antigravity")

        with tempfile.TemporaryDirectory() as tmp:
            tmp_root = Path(tmp).resolve()
            custom_app = str(tmp_root / "agy_root")
            own_override = str(tmp_root / "own_data")
            crb_override = str(tmp_root / "crb_data")

            self.assertEqual(
                get_antigravity_app_data_dir(env={"ANTIGRAVITY_APP_DATA_DIR": custom_app}),
                Path(custom_app).resolve(),
            )
            self.assertEqual(
                resolve_own_sidecar_data_dir(
                    "serial-monitor",
                    "monitor",
                    env={
                        "ANTIGRAVITY_APP_DATA_DIR": custom_app,
                        "ANTIGRAVITY_EXECUTABLE_DATA_DIR": own_override,
                    },
                ),
                Path(own_override).resolve(),
            )
            # resolve_crb_data_dir MUST NOT read ANTIGRAVITY_EXECUTABLE_DATA_DIR
            self.assertEqual(
                resolve_crb_data_dir(
                    env={
                        "ANTIGRAVITY_APP_DATA_DIR": custom_app,
                        "ANTIGRAVITY_EXECUTABLE_DATA_DIR": own_override,
                    }
                ),
                Path(custom_app).resolve()
                / "sidecar_data"
                / "cached-ram-build"
                / "manager"
                / "data",
            )
            self.assertEqual(
                resolve_crb_data_dir(
                    env={
                        "ANTIGRAVITY_APP_DATA_DIR": custom_app,
                        "ANTIGRAVITY_EXECUTABLE_DATA_DIR": own_override,
                        "CACHED_RAM_BUILD_DATA_DIR": crb_override,
                    }
                ),
                Path(crb_override).resolve(),
            )

    def test_reserved_names_and_root_subfolder(self) -> None:
        for res in ("CON", "con.txt", "NUL", "com1", "LPT9"):
            self.assertTrue(is_windows_reserved_name(res), res)
        for ok in ("console", "COM0", "LPT10", ""):
            self.assertFalse(is_windows_reserved_name(ok), ok)

        self.assertEqual(validate_root_subfolder(None), "")
        self.assertEqual(validate_root_subfolder(""), "")
        self.assertEqual(validate_root_subfolder("dev/work"), "dev\\work")
        self.assertEqual(validate_root_subfolder("crb_root"), "crb_root")

        invalid_cases = [
            "builds",
            "Cache",
            "temp/sub",
            "plugins",
            ".",
            "..",
            "...",
            "a/../b",
            "C:foo",
            "\\\\server\\share",
            "/leading",
            "trailing/",
            "a//b",
            "bad.",
            "CON",
            "a\\NUL.txt",
            "has space",
            "bad*char",
        ]
        for bad in invalid_cases:
            with self.assertRaises(ValueError, msg=f"Expected failure for {bad!r}"):
                validate_root_subfolder(bad)

    def test_sanitize_crb_user_key_parity(self) -> None:
        self.assertEqual(
            sanitize_crb_user_key("Adam", "S-1-5-21-123-456-1001"),
            "adam_1001",
        )
        self.assertEqual(
            sanitize_crb_user_key("CONTOSO\\John.Doe", "S-1-5-21-1-2-500"),
            "contoso_john.doe_500",
        )
        self.assertEqual(
            sanitize_crb_user_key("CON", "S-1-5-21-1-1002"),
            "u_con_1002",
        )
        self.assertEqual(sanitize_crb_user_key("", ""), "user_0")
        self.assertEqual(sanitize_crb_user_key("...", "invalid"), "user_0")

    def test_read_crb_ram_root(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            crb_dir = Path(tmp) / "crb"
            crb_dir.mkdir()
            cfg_path = crb_dir / "config.json"

            # Missing config -> None
            self.assertIsNone(read_crb_ram_root(env={"CACHED_RAM_BUILD_DATA_DIR": str(crb_dir)}))

            cfg_path.write_text(
                json.dumps(
                    {
                        "state": "active",
                        "pendingJob": None,
                        "volume": {"driveLetter": "r"},
                        "build": {"rootSubfolder": "work/ram"},
                    }
                ),
                encoding="utf-8",
            )
            self.assertEqual(
                read_crb_ram_root(env={"CACHED_RAM_BUILD_DATA_DIR": str(crb_dir)}),
                Path("R:\\work\\ram"),
            )

            # pendingJob set -> None
            cfg_path.write_text(
                json.dumps(
                    {
                        "state": "active",
                        "pendingJob": {"action": "Rebuild"},
                        "volume": {"driveLetter": "R"},
                        "build": {"rootSubfolder": ""},
                    }
                ),
                encoding="utf-8",
            )
            self.assertIsNone(read_crb_ram_root(env={"CACHED_RAM_BUILD_DATA_DIR": str(crb_dir)}))

            # C drive forbidden -> None
            cfg_path.write_text(
                json.dumps(
                    {
                        "state": "active",
                        "pendingJob": None,
                        "volume": {"driveLetter": "C"},
                        "build": {"rootSubfolder": ""},
                    }
                ),
                encoding="utf-8",
            )
            self.assertIsNone(read_crb_ram_root(env={"CACHED_RAM_BUILD_DATA_DIR": str(crb_dir)}))

            # Reserved rootSubfolder -> None
            cfg_path.write_text(
                json.dumps(
                    {
                        "state": "active",
                        "pendingJob": None,
                        "volume": {"driveLetter": "R"},
                        "build": {"rootSubfolder": "builds"},
                    }
                ),
                encoding="utf-8",
            )
            self.assertIsNone(read_crb_ram_root(env={"CACHED_RAM_BUILD_DATA_DIR": str(crb_dir)}))


if __name__ == "__main__":
    unittest.main()
