"""Deterministic test-ordering helpers and CLI runner for Python unittest suites."""

from __future__ import annotations

import argparse
import hashlib
import importlib.util
import os
import secrets
import sys
import unittest
from collections.abc import Mapping
from pathlib import Path

_VALID_MODES = frozenset({"shuffle", "reverse", "canonical"})
_MAX_INT32 = 2_147_483_647
_PRINTED_BANNER = False


def _normalize_mode(raw: str | None) -> str:
    if raw is None or not str(raw).strip():
        return "shuffle"
    norm = str(raw).strip().lower()
    if norm not in _VALID_MODES:
        raise ValueError(f"Invalid test order mode {raw!r}. Expected shuffle, reverse, or canonical.")
    return norm


def _parse_seed(raw: str | int | None) -> int | None:
    if raw is None:
        return None
    if isinstance(raw, bool):
        raise ValueError(f"Invalid test order seed {raw!r}.")
    if isinstance(raw, int):
        if raw < 1 or raw > _MAX_INT32:
            raise ValueError(f"Invalid test order seed {raw!r}. Expected 1..{_MAX_INT32}.")
        return raw
    text = str(raw).strip()
    if not text:
        return None
    if not text.isdigit():
        raise ValueError(f"Invalid test order seed {raw!r}. Expected 1..{_MAX_INT32}.")
    val = int(text, 10)
    if val < 1 or val > _MAX_INT32:
        raise ValueError(f"Invalid test order seed {raw!r}. Expected 1..{_MAX_INT32}.")
    return val


def resolve_test_order(env: Mapping[str, str] | None = None) -> tuple[str, int]:
    global _PRINTED_BANNER
    env_map = os.environ if env is None else env
    mode = _normalize_mode(env_map.get("AGY_TEST_ORDER"))
    existing_seed = _parse_seed(env_map.get("AGY_TEST_SEED"))
    had_seed = existing_seed is not None
    seed = existing_seed if existing_seed is not None else secrets.randbelow(_MAX_INT32) + 1

    if env is None and not had_seed:
        os.environ["AGY_TEST_ORDER"] = mode
        os.environ["AGY_TEST_SEED"] = str(seed)
        if not _PRINTED_BANNER:
            _PRINTED_BANNER = True
            print(f"[ORDER] Mode={mode} Seed={seed} (replay: -Order {mode} -OrderSeed {seed})", flush=True)

    return mode, seed


def _sha256_key(seed: int, salt: str, name: str) -> bytes:
    payload = f"{seed}:{salt}:{name}".encode()
    return hashlib.sha256(payload).digest()


def configure_unittest_order(
    loader: unittest.TestLoader,
    salt: str = "",
    mode: str | None = None,
    seed: int | None = None,
) -> tuple[str, int]:
    res_mode, res_seed = resolve_test_order() if (mode is None or seed is None) else (None, None)
    eff_mode = _normalize_mode(mode) if mode is not None else res_mode
    eff_seed = _parse_seed(seed) if seed is not None else res_seed
    if eff_mode is None or eff_seed is None:
        raise ValueError("Resolved test order mode and seed must not be None.")

    if eff_mode == "canonical":
        loader.sortTestMethodsUsing = lambda a, b: (a > b) - (a < b)
    elif eff_mode == "reverse":
        loader.sortTestMethodsUsing = lambda a, b: (b > a) - (b < a)
    else:

        def _shuffle_cmp(a: str, b: str) -> int:
            ka = _sha256_key(eff_seed, salt, a)
            kb = _sha256_key(eff_seed, salt, b)
            if ka != kb:
                return 1 if ka > kb else -1
            return (a > b) - (a < b)

        loader.sortTestMethodsUsing = _shuffle_cmp

    return eff_mode, eff_seed


def _normalize_item_id(raw_id: str) -> str:
    cleaned = raw_id[len("_agy_ordered_"):] if raw_id.startswith("_agy_ordered_") else raw_id
    parts = cleaned.rsplit(".", 2)
    if len(parts) >= 2:
        return f"{parts[-2]}.{parts[-1]}"
    return cleaned


def _collect_item_ids(item: unittest.TestCase | unittest.TestSuite) -> list[str]:
    if isinstance(item, unittest.TestSuite):
        ids: list[str] = []
        for child in item:
            ids.extend(_collect_item_ids(child))
        return ids
    return [_normalize_item_id(item.id())]


def _suite_item_sort_id(item: unittest.TestCase | unittest.TestSuite, index: int) -> str:
    if isinstance(item, unittest.TestSuite):
        ids = _collect_item_ids(item)
        if not ids:
            return f"empty:{index}"
        first_id = min(ids)
        return f"suite:{first_id.rsplit('.', 1)[0]}"
    return _normalize_item_id(item.id())


def order_test_suite(
    suite: unittest.TestSuite,
    salt: str = "",
    mode: str | None = None,
    seed: int | None = None,
) -> unittest.TestSuite:
    res_mode, res_seed = resolve_test_order() if (mode is None or seed is None) else (None, None)
    eff_mode = _normalize_mode(mode) if mode is not None else res_mode
    eff_seed = _parse_seed(seed) if seed is not None else res_seed
    if eff_mode is None or eff_seed is None:
        raise ValueError("Resolved test order mode and seed must not be None.")

    children: list[tuple[str, unittest.TestCase | unittest.TestSuite]] = []
    for idx, child in enumerate(suite):
        ordered_child = (
            order_test_suite(child, salt=salt, mode=eff_mode, seed=eff_seed)
            if isinstance(child, unittest.TestSuite)
            else child
        )
        item_id = _suite_item_sort_id(ordered_child, idx)
        children.append((item_id, ordered_child))

    if eff_mode == "canonical":
        children.sort(key=lambda pair: pair[0])
    elif eff_mode == "reverse":
        children.sort(key=lambda pair: pair[0], reverse=True)
    else:
        children.sort(key=lambda pair: (_sha256_key(eff_seed, salt, pair[0]), pair[0]))

    return unittest.TestSuite([pair[1] for pair in children])


def _load_target_suite(loader: unittest.TestLoader, target: str) -> unittest.TestSuite:
    target_path = Path(target)
    if target.endswith(".py") or target_path.is_file():
        resolved = target_path.resolve()
        if not resolved.is_file():
            raise FileNotFoundError(f"Test file not found: {target}")
        parent_str = str(resolved.parent)
        if parent_str not in sys.path:
            sys.path.insert(0, parent_str)
        mod_name = f"_agy_ordered_{resolved.stem}"
        spec = importlib.util.spec_from_file_location(mod_name, str(resolved))
        if spec is None or spec.loader is None:
            raise ImportError(f"Unable to load test module from {resolved}")
        module = importlib.util.module_from_spec(spec)
        sys.modules[mod_name] = module
        spec.loader.exec_module(module)
        return loader.loadTestsFromModule(module)

    return loader.loadTestsFromName(target)


def _normalize_target_salt(target: str) -> str:
    target_path = Path(target)
    if target.endswith(".py") or target_path.is_file():
        return target_path.stem
    return target.rsplit(".", 1)[-1] if "." in target else target


def main(argv: list[str] | None = None) -> int:
    sys.dont_write_bytecode = True
    parser = argparse.ArgumentParser(description="Run Python unittest targets in deterministic test order.")
    parser.add_argument("-v", "--verbose", action="store_true", help="Verbose unittest output")
    parser.add_argument("-q", "--quiet", action="store_true", help="Quiet unittest output")
    parser.add_argument("targets", nargs="+", help="Python test file paths or dotted module/test names")
    args = parser.parse_args(argv)

    mode, seed = resolve_test_order()
    verbosity = 2 if args.verbose else (0 if args.quiet else 1)

    target_entries: list[tuple[str, unittest.TestSuite]] = []
    for idx, target in enumerate(args.targets):
        salt = _normalize_target_salt(target)
        loader = unittest.TestLoader()
        loaded = _load_target_suite(loader, target)
        ordered = order_test_suite(loaded, salt=salt, mode=mode, seed=seed)
        target_entries.append((f"{idx}:{salt}", ordered))

    if len(target_entries) > 1:
        if mode == "canonical":
            pass
        elif mode == "reverse":
            target_entries.reverse()
        else:
            target_entries.sort(key=lambda pair: (_sha256_key(seed, "targets", pair[0]), pair[0]))

    suites = [pair[1] for pair in target_entries]
    combined = unittest.TestSuite(suites) if len(suites) > 1 else suites[0]
    result = unittest.TextTestRunner(verbosity=verbosity).run(combined)
    return 0 if result.wasSuccessful() else 1


if __name__ == "__main__":
    raise SystemExit(main())
