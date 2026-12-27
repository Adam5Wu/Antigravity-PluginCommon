"""Unit and parity tests for antigravity_common.data_dir."""

from __future__ import annotations

import functools
import json
import sys
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
PY_ROOT = REPO_ROOT / "py"
TEST_HELPER_ROOT = REPO_ROOT / "test"
for _p in (str(PY_ROOT), str(TEST_HELPER_ROOT)):
    if _p not in sys.path:
        sys.path.insert(0, _p)

from antigravity_common import (  # noqa: E402
    get_antigravity_app_data_dir,
    is_windows_reserved_name,
    read_crb_ram_root,
    resolve_crb_data_dir,
    resolve_own_sidecar_data_dir,
    sanitize_crb_user_key,
    validate_root_subfolder,
)
from test_order import (  # noqa: E402
    configure_unittest_order,
    order_test_suite,
    resolve_test_order,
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
            "tests",
            "Tests",
            "tests/sub",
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
            for reserved_sub in ("builds", "tests", "Tests"):
                cfg_path.write_text(
                    json.dumps(
                        {
                            "state": "active",
                            "pendingJob": None,
                            "volume": {"driveLetter": "R"},
                            "build": {"rootSubfolder": reserved_sub},
                        }
                    ),
                    encoding="utf-8",
                )
                self.assertIsNone(
                    read_crb_ram_root(env={"CACHED_RAM_BUILD_DATA_DIR": str(crb_dir)}),
                    msg=f"Expected None for reserved rootSubfolder {reserved_sub!r}",
                )


class TestOrderHelpers(unittest.TestCase):
    def test_resolve_test_order(self) -> None:
        mode, seed = resolve_test_order(env={})
        self.assertEqual(mode, "shuffle")
        self.assertTrue(1 <= seed <= 2_147_483_647)

        self.assertEqual(
            resolve_test_order(env={"AGY_TEST_ORDER": "REVERSE", "AGY_TEST_SEED": "1337"}),
            ("reverse", 1337),
        )
        self.assertEqual(
            resolve_test_order(env={"AGY_TEST_ORDER": "canonical", "AGY_TEST_SEED": "2147483647"}),
            ("canonical", 2_147_483_647),
        )

        for bad_env in (
            {"AGY_TEST_ORDER": "bogus", "AGY_TEST_SEED": "1"},
            {"AGY_TEST_ORDER": "shuffle", "AGY_TEST_SEED": "0"},
            {"AGY_TEST_ORDER": "shuffle", "AGY_TEST_SEED": "-3"},
            {"AGY_TEST_ORDER": "shuffle", "AGY_TEST_SEED": "abc"},
            {"AGY_TEST_ORDER": "shuffle", "AGY_TEST_SEED": "2147483648"},
        ):
            with self.assertRaises(ValueError, msg=f"Expected ValueError for {bad_env!r}"):
                resolve_test_order(env=bad_env)

    def test_configure_unittest_order_strict_weak_order(self) -> None:
        names = [f"test_{i:02d}" for i in range(15)]

        loader_canon = unittest.TestLoader()
        configure_unittest_order(loader_canon, salt="s", mode="canonical", seed=1)
        self.assertEqual(
            sorted(reversed(names), key=functools.cmp_to_key(loader_canon.sortTestMethodsUsing)),
            names,
        )

        loader_rev = unittest.TestLoader()
        configure_unittest_order(loader_rev, salt="s", mode="reverse", seed=1)
        self.assertEqual(
            sorted(names, key=functools.cmp_to_key(loader_rev.sortTestMethodsUsing)),
            list(reversed(names)),
        )

        seen_orders: list[list[str]] = []
        for seed in (1, 42, 1847291042):
            loader = unittest.TestLoader()
            configure_unittest_order(loader, salt="weak_order_probe", mode="shuffle", seed=seed)
            cmp_fn = loader.sortTestMethodsUsing

            # Irreflexivity & antisymmetry
            for a in names:
                self.assertEqual(cmp_fn(a, a), 0)
                for b in names:
                    self.assertEqual(cmp_fn(a, b), -cmp_fn(b, a))

            # Transitivity
            for a in names[:8]:
                for b in names[:8]:
                    if cmp_fn(a, b) < 0:
                        for c in names[:8]:
                            if cmp_fn(b, c) < 0:
                                self.assertLess(cmp_fn(a, c), 0)

            key_fn = functools.cmp_to_key(cmp_fn)
            s_fwd = sorted(names, key=key_fn)
            s_rev = sorted(reversed(names), key=key_fn)
            s_rot = sorted(names[5:] + names[:5], key=key_fn)
            self.assertEqual(s_fwd, s_rev)
            self.assertEqual(s_fwd, s_rot)
            seen_orders.append(s_fwd)

        self.assertEqual(len({tuple(o) for o in seen_orders}), 3)

    def test_order_test_suite_class_and_method_determinism(self) -> None:
        class _AlphaCase(unittest.TestCase):
            def test_a1(self) -> None:
                pass

            def test_a2(self) -> None:
                pass

            def test_a3(self) -> None:
                pass

        class _BetaCase(unittest.TestCase):
            def test_b1(self) -> None:
                pass

            def test_b2(self) -> None:
                pass

        class _GammaCase(unittest.TestCase):
            def test_g1(self) -> None:
                pass

            def test_g2(self) -> None:
                pass

        def _collect_ids(suite: unittest.TestSuite) -> list[str]:
            out: list[str] = []
            for item in suite:
                if isinstance(item, unittest.TestSuite):
                    out.extend(_collect_ids(item))
                else:
                    out.append(item.id().rsplit(".", 2)[-2] + "." + item.id().rsplit(".", 1)[-1])
            return out

        def _build_suite(mode: str, seed: int, salt: str = "suite_salt") -> list[str]:
            loader = unittest.TestLoader()
            configure_unittest_order(loader, salt=salt, mode=mode, seed=seed)
            raw = unittest.TestSuite(
                [
                    loader.loadTestsFromTestCase(_AlphaCase),
                    loader.loadTestsFromTestCase(_BetaCase),
                    loader.loadTestsFromTestCase(_GammaCase),
                ]
            )
            ordered = order_test_suite(raw, salt=salt, mode=mode, seed=seed)
            return _collect_ids(ordered)

        canon = _build_suite("canonical", 1)
        self.assertEqual(
            canon,
            [
                "_AlphaCase.test_a1",
                "_AlphaCase.test_a2",
                "_AlphaCase.test_a3",
                "_BetaCase.test_b1",
                "_BetaCase.test_b2",
                "_GammaCase.test_g1",
                "_GammaCase.test_g2",
            ],
        )
        self.assertEqual(_build_suite("reverse", 1), list(reversed(canon)))

        # Determinism across repeated runs & variance across distinct seeds
        self.assertEqual(_build_suite("shuffle", 101), _build_suite("shuffle", 101))
        multi_seed = [tuple(_build_suite("shuffle", s)) for s in (101, 202, 303, 404)]
        self.assertGreaterEqual(len(set(multi_seed)), 3)

        # Verify class-level reordering happens (not only within fixed class order)
        class_sequences = set()
        for s in (101, 202, 303, 404, 505, 606):
            ids = _build_suite("shuffle", s)
            classes_in_order = tuple(dict.fromkeys(item.split(".", 1)[0] for item in ids))
            class_sequences.add(classes_in_order)
        self.assertGreater(len(class_sequences), 1)


if __name__ == "__main__":
    unittest.main()
