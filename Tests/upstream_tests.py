#!/usr/bin/env python3
"""Linux: the built engine passes upstream's own functional tests, which come with its pinned source.

usage: upstream_tests.py CORE     Needs root or sudo, because upstream uses network namespaces.
A patch that changes upstream behaviour on purpose names the affected tests as "replaces" in
Build/features.json. Exactly those must fail.
"""
import json
import os
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]


def main(core):
    patches = json.loads((ROOT / 'Build/features.json').read_bytes())['patches']
    replaced = {test for patch in patches for test in patch.get('replaces', [])}
    # Python must not leave cache files in the engine source, least of all as root.
    command = ['env', 'PYTHONDONTWRITEBYTECODE=1', 'HEVTEST_SLOW=1', str(core / 'tests/run.sh'), 'func', '--no-build']
    result = subprocess.run((['sudo'] if os.geteuid() else []) + command, text=True, timeout=600,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    print(result.stdout)
    count = re.search(r'^Ran (\d+) tests', result.stdout, re.M)
    if not count or 'skipped=' in result.stdout:
        raise SystemExit('FAIL: the suite did not run completely')
    failed = set(re.findall(r'^(?:FAIL|ERROR): (\w+) ', result.stdout, re.M))
    if failed != replaced:
        raise SystemExit(f'FAIL: failed: {sorted(failed - replaced)}, declared but passed: {sorted(replaced - failed)}')
    print(f'PASS: {count[1]} upstream tests, {len(replaced)} of them replaced by a patch')


if __name__ == '__main__':
    main(Path(sys.argv[1]).resolve())
