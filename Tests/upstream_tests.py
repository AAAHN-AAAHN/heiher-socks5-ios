#!/usr/bin/env python3
"""Linux: the built engine passes upstream's own functional tests, which come with its pinned source.

usage: upstream_tests.py CORE     Needs root or sudo, because upstream uses network namespaces.
A patch that changes upstream behaviour on purpose names the affected tests as "replaces" in
Build/features.json. Exactly those must fail.
A few tests can fail by chance on every engine, also on that of upstream. Some send a signal as soon as the
server listens, which is just before it can handle signals. If up to three other tests fail, each of them is
therefore repeated alone and must pass three times in a row.
"""
import json
import os
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]


def run(core, *options):
    """The number of tests and the names of those that failed."""
    # Only root may end the suite. Python must not leave cache files in the engine source, least of all as root.
    command = ['timeout', '-k', '5', '600', 'env', 'PYTHONDONTWRITEBYTECODE=1', 'HEVTEST_SLOW=1',
               str(core / 'tests/run.sh'), 'func', '--no-build', *options]
    result = subprocess.run((['sudo'] if os.geteuid() else []) + command, text=True,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    print(result.stdout, flush=True)
    count = re.search(r'^Ran (\d+) tests? ', result.stdout, re.M)
    failed = set(re.findall(r'^(?:FAIL|ERROR): (\S+) ', result.stdout, re.M))
    # A module that cannot be loaded has a dotted name. A failed cleanup has none, only the exit status shows it.
    if (not count or not int(count[1]) or 'skipped=' in result.stdout or bool(result.returncode) != bool(failed)
            or any('.' in name for name in failed)):
        raise SystemExit('FAIL: the suite did not run completely')
    return int(count[1]), failed


def main(core):
    patches = json.loads((ROOT / 'Build/features.json').read_bytes())['patches']
    replaced = {test for patch in patches for test in patch.get('replaces', [])}
    count, failed = run(core)
    if len(failed - replaced) <= 3:
        for test in sorted(failed - replaced):
            if all(not run(core, '-k', test)[1] for _ in range(3)):
                failed.remove(test)
                print(f'NOTE: {test} failed once, then passed three times alone')
    if failed != replaced:
        raise SystemExit(f'FAIL: failed: {sorted(failed - replaced)}, declared but passed: {sorted(replaced - failed)}')
    print(f'PASS: {count} upstream tests, {len(replaced)} of them replaced by a patch')


if __name__ == '__main__':
    main(Path(sys.argv[1]).resolve())
