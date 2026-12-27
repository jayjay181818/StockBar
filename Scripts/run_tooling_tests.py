#!/usr/bin/env python3
"""Run the tests in Scripts/tests several at a time.

Most of them start shell scripts and wait for them, so one after another they
spend more time waiting than working. Each test runs in a process of its own,
as `python3 -B -m unittest <module>.<Class>.<test>` would run it, so tests
cannot affect each other. Each already makes its own temporary folder.

    python3 -B Scripts/run_tooling_tests.py [--jobs N] [--tests folder]

Exits 0 only if every test that unittest discovers was run and passed.
"""
import argparse
import os
import subprocess
import sys
import time
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

TESTS = Path(__file__).resolve().parent / 'tests'


def test_ids(suite):
    for item in suite:
        if isinstance(item, unittest.TestSuite):
            yield from test_ids(item)
        else:
            yield item.id()


def discover(folder):
    """Every test's name, or the errors of the files that could not be loaded."""
    loader = unittest.TestLoader()
    ids = list(test_ids(loader.discover(str(folder), pattern='test_*.py')))
    return ids, loader.errors


def run_one(folder, test_id):
    started = time.monotonic()
    done = subprocess.run([sys.executable, '-B', '-m', 'unittest', test_id], cwd=folder,
                          stdin=subprocess.DEVNULL, capture_output=True, text=True, errors='replace')
    # A name that matches no test exits 0 on older Pythons; "Ran 1 test" is the proof that it ran.
    passed = done.returncode == 0 and 'Ran 1 test in' in done.stderr
    return test_id, passed, time.monotonic() - started, done.stdout + done.stderr


def main(argv=None):
    parser = argparse.ArgumentParser(description='Run the tooling tests several at a time.')
    # The tests mostly wait for the processes they start, so one more than the
    # number of cores is still useful; the limit keeps a large Mac responsive.
    parser.add_argument('--jobs', type=int, default=min(6, (os.cpu_count() or 2) + 1))
    parser.add_argument('--tests', type=Path, default=TESTS)
    options = parser.parse_args(argv)
    if options.jobs < 1:
        parser.error('--jobs must be at least 1')

    folder = options.tests.resolve()
    sys.dont_write_bytecode = True
    ids, errors = discover(folder)
    if errors:
        print('\n'.join(errors), file=sys.stderr)
        print('Some test files could not be loaded, so no test was run.', file=sys.stderr)
        return 1
    if not ids:
        print(f'No tests found in {folder}', file=sys.stderr)
        return 1

    started = time.monotonic()
    with ThreadPoolExecutor(options.jobs) as pool:
        results = list(pool.map(lambda test_id: run_one(folder, test_id), ids))
    failures = [result for result in results if not result[1]]
    for test_id, _, _, output in failures:
        print(f'{"=" * 70}\n{test_id}\n{output}', file=sys.stderr)
    slowest = max(results, key=lambda result: result[2])
    print(f'Ran {len(results)} tests in {time.monotonic() - started:.1f}s, {options.jobs} at a time '
          f'({sum(result[2] for result in results):.1f}s one after another). '
          f'Slowest: {slowest[0]} {slowest[2]:.1f}s')
    if failures:
        # Last, so the names are in view however long the output above is.
        print(f'{len(failures)} of {len(results)} tests failed:', file=sys.stderr)
        for test_id, *_ in failures:
            print(f'  {test_id}', file=sys.stderr)
        return 1
    print('OK')
    return 0


if __name__ == '__main__':
    sys.exit(main())
