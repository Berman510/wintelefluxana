"""Runs the unit tests class by class, several at the same time, and says what failed or was skipped.

    python linux/tests/run.py [--may-skip TEXT] [--jobs N] [MODULE ...]

With --may-skip, a test that was skipped for another reason than one holding TEXT is a failure, and so is a test that did not run at all.
CI uses it, because a skipped test is one that nobody would miss."""

from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys
import time
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

LINUX = Path(__file__).resolve().parent.parent
RAN = re.compile(r"^Ran (\d+) tests? in", re.M)
SKIPPED = re.compile(r"^(.*) \.\.\. (?:.*\n)??.*skipped (['\"])(.*)\2$", re.M)


def classes(modules: list[str]) -> dict[str, int]:
    """Every class with tests, and how many it has."""
    found: dict[str, int] = {}

    def look(suite: unittest.TestSuite) -> None:
        for one in suite:
            if isinstance(one, unittest.TestSuite):
                look(one)
            elif type(one).__module__.startswith("unittest."):      # the module cannot be imported
                raise SystemExit(f"{one.id()} cannot be loaded:\n{getattr(one, '_exception', '')}")
            else:
                name = f"{type(one).__module__}.{type(one).__qualname__}"
                found[name] = found.get(name, 0) + 1
    look(unittest.defaultTestLoader.loadTestsFromNames([f"tests.{m}" for m in modules]))
    return found


def run(name: str) -> tuple[str, int, str, float]:
    began = time.monotonic()
    done = subprocess.run([sys.executable, "-B", "-m", "unittest", "-v", name], cwd=LINUX, stdin=subprocess.DEVNULL,
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT, encoding="utf-8", errors="replace", check=False,
                          env={**os.environ, "PYTHONIOENCODING": "utf-8"})
    return name, done.returncode, done.stdout, time.monotonic() - began


def main() -> int:
    this = argparse.ArgumentParser(allow_abbrev=False)
    this.add_argument("--may-skip", metavar="TEXT", help="fail for every other reason; an empty text allows none")
    this.add_argument("--jobs", type=int, default=os.cpu_count() or 2)
    this.add_argument("modules", nargs="*", metavar="MODULE")
    options = this.parse_args()
    sys.path.insert(0, str(LINUX))
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    wanted = classes(options.modules or sorted(p.stem for p in Path(__file__).parent.glob("test_*.py")))
    bad, total, left_out = [], 0, 0
    with ThreadPoolExecutor(options.jobs) as pool:
        for name, code, text, took in pool.map(run, wanted):
            count = RAN.search(text)
            ran = int(count[1]) if count else 0
            skipped = [found[3] for found in SKIPPED.finditer(text)]
            total, left_out = total + ran, left_out + len(skipped)
            why = []
            if code:
                why.append("failed")
            if ran != wanted[name]:
                why.append(f"only {ran} of {wanted[name]} tests ran")
            if options.may_skip is not None:
                why += [f"skipped: {s}" for s in sorted(set(skipped)) if not (options.may_skip and options.may_skip in s)]
            print(f"{'FAIL' if why else 'ok':<5}{name:<50}{ran:>4} tests{took:>7.1f} s{f'  {len(skipped)} skipped' if skipped else ''}", flush=True)
            if why:
                bad.append(f"{name}: {'; '.join(why)}")
                if code:
                    print(text, flush=True)
    print(f"\n{total} tests, {left_out} skipped, {len(bad)} classes with a problem")
    print("\n".join(bad))
    return 1 if bad or not total else 0


if __name__ == "__main__":
    sys.exit(main())
