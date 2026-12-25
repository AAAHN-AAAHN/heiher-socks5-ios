#!/usr/bin/env python3
"""The documentation checker accepts this branch and rejects each kind of damage for its own reason."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
MANIFEST = json.loads((ROOT / 'docs/documentation.json').read_bytes())
PARENT = 'docs/upstream/README.md' if MANIFEST['branch'] == 'main' else 'docs/main-baseline.md'
REPOSITORY = 'https://github.com/AAAHN-AAAHN/heiher-socks5-ios'


def own(edit):
    """Edit the README and its mirror alike."""
    def change(root):
        text = edit((root / 'README.md').read_text())
        for path in ('README.md', MANIFEST['readme_mirror']):
            (root / path).write_bytes(text.encode())
    return change


def add(text):
    return own(lambda old: old + '\n' + text + '\n')


def swap(old, new):
    return own(lambda text: text.replace(old, new, 1))


def append(path):
    return lambda root: (root / path).write_bytes((root / path).read_bytes() + b'\nChanged.\n')


def manifest(**values):
    return lambda root: (root / 'docs/documentation.json').write_text(json.dumps(MANIFEST | values))


def replace_with_link(root):
    (root / PARENT).unlink()
    (root / PARENT).symlink_to(root / 'LICENSE')


CASES = [
    ('valid', lambda root: None, None),
    ('parent content', append(PARENT), 'Inherited document changed'),
    ('parent missing', lambda root: (root / PARENT).unlink(), 'Document inventory differs'),
    ('parent link', replace_with_link, 'Inherited document changed'),
    ('parent mode', lambda root: (root / PARENT).chmod(0o755), 'Inherited document changed'),
    ('principles', append('docs/top-level-principles.md'), ('Inherited document changed', 'Governing principles changed')),
    ('extra document', lambda root: (root / 'docs/extra.md').write_text('Extra.\n'), 'Document inventory differs'),
    ('masked parent', manifest(owned_documents=MANIFEST['owned_documents'] + [PARENT]), 'Owned document replaces'),
    ('mirror', append('README.md'), 'README and its mirror differ'),
    ('parent set', manifest(parents={}), 'Unexpected identity or parents'),
    ('unknown branch', manifest(branch='feature/other'), 'Unknown branch'),
    ('frozen commit', manifest(frozen_source='0' * 40), 'The frozen commit is not merged'),
    ('code content', append('Socks5/Socks5App.swift'), 'Code differs from the frozen commit'),
    ('code mode', lambda root: (root / 'Socks5/Socks5App.swift').chmod(0o755), 'Code differs from the frozen commit'),
    ('code added', lambda root: (root / 'Socks5/Extra.swift').write_text('\n'), 'Code differs from the frozen commit'),
    ('code missing', lambda root: (root / 'LICENSE').unlink(), 'Code differs from the frozen commit'),
    ('section renamed', swap('## Purpose and scope', '## Purpose'), 'Sections'),
    ('section empty', own(lambda text: text.split('## Purpose')[0] + '## Purpose and scope\n\n## Functional'
                          + text.split('## Functional', 1)[1]), 'Empty section'),
    ('second title', add('# Another title'), 'Title'),
    ('line format', own(lambda text: text.replace('\n', '\r\n')), 'Line format'),
    ('trailing space', add('Text. \nText.'), 'Trailing space'),
    ('code block', add('```text\nopen'), 'Unclosed code block'),
    ('date', add('Checked 2026-01-01.'), 'Dated or historical text'),
    ('written date', add('Checked Nov 12, 2026.'), 'Dated or historical text'),
    ('month', add('Checked in December 2026.'), 'Dated or historical text'),
    ('month in numbers', add('Checked in 2026-12.'), 'Dated or historical text'),
    ('numeric date', add('Checked 25.12.2026.'), 'Dated or historical text'),
    ('history', add('**What changed** in this version.'), 'Dated or historical text'),
    ('inline link', add('[Missing](missing.md "Title")'), 'Broken link'),
    ('reference link', add('[Missing][1]\n\n[1]: missing.md'), 'Broken link'),
    ('undefined reference', add('[Missing][label]'), 'Undefined reference'),
    ('automatic link', add(f'<{REPOSITORY}/blob/main/missing.md>'), 'Broken link'),
    ('HTML link', add('<a href="missing.md">Missing</a>'), 'Broken link'),
    ('missing section', add('```bash\n# Every check\n```\n[Missing](#every-check)'), 'Missing section'),
    ('outside link', add('[Outside](../../outside.md)'), 'Link leaves the repository'),
    ('unrelated branch', add(f'[Other]({REPOSITORY}/blob/other/README.md)'), 'Link outside this branch'),
    ('link scheme', add('[Unsafe](javascript:bad)'), 'Invalid link'),
    ('missing path', add('See `Build/missing.py`.'), 'Missing path'),
    ('missing path in a command', add('Run `python3 Build/missing.py NAME`.'), 'Missing path'),
    ('missing path in a code block', add('```bash\npython3 Build/missing.py\n```'), 'Missing path'),
    ('comment in a code block', add('```bash\n# Every check\nbash Build/build.sh checks\n```'), None),
    ('unknown commit', add('Built from 1234567890abcdef1234567890abcdef12345678.'), 'Unknown commit'),
]


def main():
    with tempfile.TemporaryDirectory(prefix='documentation-contract-') as directory:
        for number, (name, change, expected) in enumerate(CASES):
            root = Path(directory) / str(number)
            subprocess.run(['git', '-C', str(ROOT), 'worktree', 'add', '--quiet', '--detach', str(root), 'HEAD'], check=True)
            try:
                change(root)
                result = subprocess.run([sys.executable, str(ROOT / 'Build/check_documentation.py'), '--root', str(root)],
                                        capture_output=True, text=True, timeout=90)
            finally:
                subprocess.run(['git', '-C', str(ROOT), 'worktree', 'remove', '--force', str(root)], check=True)
            reasons = (expected,) if isinstance(expected, str) else expected
            accepted = result.returncode == 0 if reasons is None else (
                result.returncode == 1 and any(result.stderr.startswith('FAIL: ' + reason) for reason in reasons))
            if not accepted:
                raise SystemExit(f'FAIL: {name}: {result.returncode} {result.stdout} {result.stderr}')
            print('PASS', name, '-', result.stderr.strip() or 'accepted')


if __name__ == '__main__':
    main()
