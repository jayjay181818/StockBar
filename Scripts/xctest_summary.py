#!/usr/bin/env python3
"""Print what an XCTest result bundle says: each failure, then the totals.

When Xcode runs test classes in several processes its log names the tests that
failed but leaves out why. The result bundle has the reasons.

    python3 Scripts/xctest_summary.py build/results/test-….xcresult

Exits 1 if the bundle cannot be read or holds no tests.
"""
import json
import subprocess
import sys


def walk(node, case=None):
    """Yield (test case, node) for everything below `node`."""
    if node.get('nodeType') == 'Test Case':
        case = node
    yield case, node
    for child in node.get('children', []):
        yield from walk(child, case)


def summarise(results):
    """The lines to print, and how many tests ran or were skipped."""
    lines, counts = [], {}
    for top in results.get('testNodes', []):
        for case, node in walk(top):
            if node is case:
                counts[node.get('result')] = counts.get(node.get('result'), 0) + 1
            elif node.get('nodeType') == 'Failure Message':
                place = node.get('sourceLocation') or {}
                where = f"{place['filePath']}:{place.get('lineNumber', 0)}: " if place.get('filePath') else 'XCTest: '
                name = case.get('nodeIdentifier') or case.get('name') if case else 'outside any test'
                lines.append(f"{where}error: {name} : {node.get('name')}")
    total, failed, skipped = sum(counts.values()), counts.get('Failed', 0), counts.get('Skipped', 0)
    # The words XCTest itself uses when it runs in one process.
    lines.append(f"Executed {total} tests, with {f'{skipped} tests skipped and ' if skipped else ''}{failed} failures")
    return lines, total


def main(bundle):
    done = subprocess.run(['xcrun', 'xcresulttool', 'get', 'test-results', 'tests', '--compact', '--path', bundle],
                          capture_output=True, text=True)
    try:
        lines, total = summarise(json.loads(done.stdout))
    except ValueError:
        print(f'error: could not read the test results in {bundle}\n{done.stderr}', file=sys.stderr)
        return 1
    print('\n'.join(lines))
    if total == 0:
        print(f'error: no tests ran, according to {bundle}', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    sys.exit(main(sys.argv[1]))
