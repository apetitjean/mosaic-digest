#!/usr/bin/env python3
"""Run every browser test_*.py module once, without pytest duplicate discovery."""
from __future__ import annotations

import importlib.util
import json
from pathlib import Path
import sys

HERE = Path(__file__).resolve().parent


def load_module(path: Path):
    spec = importlib.util.spec_from_file_location(path.stem, path)
    module = importlib.util.module_from_spec(spec)
    sys.modules[path.stem] = module
    spec.loader.exec_module(module)
    return module


def main() -> int:
    paths = sorted(HERE.glob("test_*.py"))
    if not paths:
        raise RuntimeError("No browser test_*.py modules found")
    results = []
    for path in paths:
        module = load_module(path)
        try:
            code = module.main()
            results.append({"test": path.name, "exit_code": code})
        except Exception as exc:
            results.append({"test": path.name, "exit_code": 1, "error": str(exc)})
    failed = [result for result in results if result["exit_code"] != 0]
    print(json.dumps({"status": "PASS" if not failed else "FAIL", "suites": results}, indent=2))
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())
