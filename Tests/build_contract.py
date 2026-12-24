#!/usr/bin/env python3
"""Build/check.py accepts valid repositories and rejects each damaged input for its own reason."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'Build'))
sys.dont_write_bytecode = True
from repository import PARENTS  # noqa: E402

IDENTITY = ['-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid', '-c', 'commit.gpgsign=false']
LOG = {'name': 'tcp', 'stage': 'native', 'command': ['true']}


def git(root, *args):
    return subprocess.run(['git', '-C', str(root), *IDENTITY, *args], check=True, capture_output=True, text=True).stdout.strip()


def commit(root, files, parents=()):
    """Commit exactly these files, with real parents, and check the commit out."""
    if not (root / '.git').exists():
        git(root.parent, 'init', '-q', str(root))
    for path in git(root, 'ls-files').splitlines():
        (root / path).unlink(missing_ok=True)
    for path, data in files.items():
        (root / path).parent.mkdir(parents=True, exist_ok=True)
        (root / path).write_text(data)
    git(root, 'add', '-A')
    links = [option for parent in parents for option in ('-p', parent)]
    sha = git(root, 'commit-tree', git(root, 'write-tree'), '-m', 'Fixture', *links)
    git(root, 'reset', '-q', '--hard', sha)
    return sha


def expect(name, root, reason, *arguments):
    """The checker succeeds, or fails with exactly this kind of reason."""
    result = subprocess.run([sys.executable, str(root / 'Build/check.py'), *map(str, arguments)],
                            capture_output=True, text=True, env={**os.environ, 'PYTHONDONTWRITEBYTECODE': '1'})
    if (result.returncode != 0) != bool(reason) or reason not in result.stderr:
        raise SystemExit(f'FAIL: {name}: exit {result.returncode}\n{result.stdout}\n{result.stderr}')
    print('PASS', name)
    return result.stdout


class Repository:
    """Every branch of the real structure, each adding one file, and three edits of one shared file."""
    changes = {
        'main': {'Build/check.py': (ROOT / 'Build/check.py').read_text(), 'Build/repository.py': (ROOT / 'Build/repository.py').read_text(),
                 'Build/upstream.json': '{"sources": {}}'},
        'feature/udp-compat': {'Patches/udp.patch': 'udp'},
        'feature/traffic-statistics': {'Socks5/Statistics.swift': 'statistics', 'Socks5/App.swift': 'statistics'},
        'feature/background': {'Socks5/Background.swift': 'background', 'Socks5/App.swift': 'background'},
        'feature/server-control': {'Socks5/Server.swift': 'server'},
        'feature/settings-persistence': {'Socks5/Settings.swift': 'settings', 'Socks5/Server.swift': 'settings server'},
        'feature/app-icon': {'Socks5/Icon.png': 'icon'},
        'release/integrated': {'Socks5/App.swift': 'integrated'},
    }

    def __init__(self, root):
        self.root = root
        self.files, self.heads = {'upstream': {'Socks5/App.swift': 'app', 'LICENSE': 'license'}}, {}
        self.heads['upstream'] = commit(root, self.files['upstream'])
        for name in PARENTS:
            if name != 'upstream':
                self.files[name] = self.inherit(name) | self.changes[name]
                self.heads[name] = self.commit(name)

    def inherit(self, name):
        merged = {}
        for parent in PARENTS[name]:
            merged |= {path: data for path, data in self.files[parent].items() if path not in merged
                       or data != self.files['main'].get(path)}
        return merged

    def commit(self, name, files=None, owns=None, checks=(LOG,), parents=None, merge=None):
        parents = {parent: self.heads[parent] for parent in PARENTS[name]} if parents is None else parents
        features = {'name': 'fixture', 'patches': [], 'ui': [], 'checks': list(checks),
                    'owns': sorted(self.changes[name]) if owns is None else owns}
        manifest = {'branch': name, 'parents': parents}
        return commit(self.root, (files or self.files[name]) | {'Build/features.json': json.dumps(features),
                      'docs/documentation.json': json.dumps(manifest)}, merge or list(parents.values()))


def inheritance(root):
    fixture = Repository(root)
    release, background = 'release/integrated', 'feature/background'
    for name in PARENTS:
        if name != 'upstream':
            git(root, 'reset', '-q', '--hard', fixture.heads[name])
            expect('inheritance of ' + name, root, '', 'inheritance')
    files = fixture.files[background]
    newer = fixture.commit('feature/udp-compat', fixture.files['feature/udp-compat'] | {'Patches/udp.patch': 'newer'})
    cases = [
        ('changed parent file', background, {'files': files | {'Patches/udp.patch': 'other'}}, 'Undeclared change of an inherited file: Patches/udp.patch'),
        ('removed parent file', background, {'files': {k: v for k, v in files.items() if k != 'LICENSE'}}, 'Undeclared change of an inherited file: LICENSE'),
        ('undeclared new file', background, {'owns': ['Socks5/App.swift']}, 'Undeclared change of an inherited file: Socks5/Background.swift'),
        ('stale ownership', background, {'owns': ['Socks5/', 'Tests/']}, 'Unused ownership: Tests/'),
        ('lost parent check', background, {'checks': ()}, 'checks of feature/udp-compat are missing or reordered'),
        ('undeclared merge of two changes', release, {'owns': []}, 'Undeclared change of an inherited file: Socks5/App.swift'),
        ('older version of a file', release, {'files': fixture.files[release] | {'Socks5/Server.swift': 'server'}}, 'Undeclared change of an inherited file: Socks5/Server.swift'),
        ('unmerged parent', background, {'merge': [fixture.heads['main']]}, 'is not merged into HEAD'),
        ('other parents', background, {'parents': {'main': fixture.heads['main']}}, 'Unexpected identity or parents'),
        ('two versions of an ancestor', release, {'parents': {name: fixture.heads[name] for name in PARENTS[release]}
                                                  | {'feature/udp-compat': newer}}, 'Parents inherit different commits of feature/udp-compat'),
    ]
    for name, branch, change, reason in cases:
        fixture.commit(branch, **change)
        expect(name, root, reason, 'inheritance')


def engine(root, core):
    """Patches apply to the exact engine commit only and are removed without a trace."""
    sha = commit(core, {'src/main.c': 'int main(void);\n', '.gitignore': 'bin/\n*.mk\n'})
    patch = 'diff --git a/src/main.c b/src/main.c\n--- a/src/main.c\n+++ b/src/main.c\n@@ -1 +1 @@\n-int main(void);\n+int start(void);%s\n'
    files = {path: (ROOT / path).read_text() for path in ('Build/check.py', 'Build/repository.py')}
    files |= {'Build/upstream.json': json.dumps({'sources': {'.': sha}}), 'Patches/a.patch': patch % '',
              'Build/features.json': json.dumps({'name': 'fixture', 'checks': [], 'patches': [{'repository': '.', 'file': 'a.patch'}]})}
    commit(root, files)
    main = core / 'src/main.c'

    def restore():
        git(core, 'checkout', '-q', '-f', sha)
        git(core, 'clean', '-qfdx')
        git(core, 'update-index', '--no-assume-unchanged', 'src/main.c')

    (core / 'bin').mkdir()
    (core / 'bin/output').write_text('build output')
    expect('apply', root, '', 'apply', core)
    assert main.read_text() == 'int start(void);\n'
    expect('reverse', root, '', 'reverse', core)
    assert main.read_text() == 'int main(void);\n'
    expect('apply again', root, '', 'apply', core)
    (core / 'extra.c').write_text('int extra;\n')
    expect('file left behind', root, 'Unexpected engine file', 'reverse', core)
    for name, change, reason in [
            ('changed engine', lambda: main.write_text('int other;\n'), 'Changed source'),
            ('changed mode', lambda: main.chmod(0o755), 'Changed source'),
            ('missing file', main.unlink, 'Changed source'),
            ('hidden change', lambda: (git(core, 'update-index', '--assume-unchanged', 'src/main.c'), main.write_text('int other;\n')), 'Changed source'),
            ('ignored make input', lambda: (core / 'configs.mk').write_text('CC = other\n'), 'Unexpected engine file'),
            ('other commit', lambda: git(core, 'commit', '-q', '--allow-empty', '-m', 'Other'), 'is not at')]:
        restore()
        change()
        expect(name, root, reason, 'apply', core)
    restore()
    (root / 'Patches/a.patch').write_text(patch % ' ')
    expect('patch with trailing space', root, 'CalledProcessError', 'apply', core)


def stages(root):
    """Every failing check is reported with its output, and the others still run."""
    command = [sys.executable, '-c', 'import sys; print("argument", sys.argv[1:]); sys.exit(sys.argv[1] == "bad")']
    checks = [{'name': name, 'stage': stage, 'command': command + [name, '{mode}', '{core}', '{out}']}
              for name, stage in (('good', 'host'), ('bad', 'native'), ('last', 'native'))]
    (root / 'Build/features.json').write_text(json.dumps({'name': 'fixture', 'patches': [], 'checks': checks}))
    expect('passing stage', root, '', 'run', 'host')
    shown = expect('failing stage', root, 'native checks: bad-splice', 'run', 'native', 'splice')
    assert 'FAIL bad-splice' in shown and 'PASS last-splice' in shown and shown.count('argument') == 1
    assert str(root / '.build/core') in shown and str(root / 'artifacts/fixture/bad-splice') in shown


def upstream(root, core):
    """Upstream's tests must all run, and exactly the tests a patch replaces may fail. Another one must pass alone."""
    (root / 'Tests').mkdir()
    shutil.copy(ROOT / 'Tests/upstream_tests.py', root / 'Tests')
    config = {'name': 'fixture', 'patches': [{'file': 'a.patch', 'replaces': ['test_old']}], 'checks': []}
    (root / 'Build/features.json').write_text(json.dumps(config))
    (core / 'tests').mkdir()
    suite = core / 'tests/run.sh'
    old, new, ran = 'FAIL: test_old (functional.a.test_old)', 'ERROR: test_new (functional.a.test_new)', 'Ran 9 tests in 1s'
    alone, many = 'Ran 1 test in 1s', [new.replace('new', f'new{number}') for number in range(4)]
    unexpected = "failed: ['test_new'], declared but passed: []"
    # What each run of the suite prints. Every run after the first one is a repetition of test_new alone.
    for name, runs, reason in [('replaced test', [[old, ran, 'FAILED (failures=1)']], None),
                               ('failure by chance', [[old, new, ran]] + 3 * [[alone, 'OK']], None),
                               ('new failure', [[old, new, ran], [new, alone]], unexpected),
                               ('frequent failure', [[old, new, ran], [alone], [alone], [new, alone]], unexpected),
                               ('many failures', [[old, *many, ran]], "failed: ['test_new0', 'test_new1', 'test_new2', 'test_new3']"),
                               ('stale declaration', [[ran, 'OK']], "failed: [], declared but passed: ['test_old']"),
                               ('skipped test', [[old, ran, 'FAILED (failures=1, skipped=1)']], 'did not run completely'),
                               ('stopped suite', [[old]], 'did not run completely')]:
        (core / 'calls').unlink(missing_ok=True)
        for number, lines in enumerate(runs, 1):
            (core / f'run{number}').write_text(''.join(line + '\n' for line in lines))
        suite.write_text(f'#!/bin/sh\necho "$*" >> "{core}/calls"\ncat "{core}/run$(wc -l < "{core}/calls" | tr -d " ")"\n')
        suite.chmod(0o755)
        result = subprocess.run([sys.executable, str(root / 'Tests/upstream_tests.py'), str(core)], capture_output=True, text=True)
        assert (result.returncode == 0) == (reason is None) and (reason or 'PASS: 9 upstream tests, 1') in result.stdout + result.stderr, result
        calls = (core / 'calls').read_text().splitlines()
        assert calls == ['func --no-build'] + (len(runs) - 1) * ['func --no-build -k test_new'], calls
        print('PASS', name)


def packages(root, folder):
    """A source copy and an IPA must match the commit and the archived app byte for byte."""
    copy, app, path = folder / 'copy', folder / 'Socks5.app', folder / 'app.ipa'
    sha = git(root, 'rev-parse', 'HEAD')
    git(root, 'worktree', 'add', '-q', '--detach', str(copy), sha)
    (copy / '.git').unlink()
    expect('source copy', root, '', 'source', copy, sha)
    (copy / 'Patches/a.patch').write_text('other')
    expect('changed source copy', root, 'Changed source', 'source', copy, sha)
    app.mkdir()
    (app / 'Socks5').write_text('binary')
    (app / 'Socks5').chmod(0o755)
    (app / 'Info.plist').write_text('info')
    for name, edit, reason in [('IPA', {}, ''), ('IPA bytes', {'Info.plist': b'other'}, 'The IPA differs'),
                               ('IPA file missing', {'Info.plist': None}, 'The IPA differs'),
                               ('IPA extra file', {'extra': b'extra'}, 'The IPA differs'),
                               ('IPA mode', {'Socks5': 0o644}, 'The IPA differs')]:
        entries = {file.name: file.read_bytes() for file in app.iterdir()} | {k: v for k, v in edit.items() if not isinstance(v, int)}
        with zipfile.ZipFile(path, 'w') as payload:
            for file, data in entries.items():
                if data is not None:
                    entry = zipfile.ZipInfo('Payload/Socks5.app/' + file)
                    mode = edit[file] if isinstance(edit.get(file), int) else 0o755 if file == 'Socks5' else (app / 'Info.plist').stat().st_mode
                    entry.external_attr = (0o100000 | mode) << 16
                    payload.writestr(entry, data)
        expect(name, root, reason, 'ipa', path, app)


def build(root):
    """A failing step ends the build with its output; earlier results are never reported as new."""
    shutil.copy(ROOT / 'Build/build.sh', root / 'Build/build.sh')
    git(root, 'add', '-A')
    git(root, 'commit', '-q', '-m', 'Build')
    result = subprocess.run(['bash', 'Build/build.sh', 'checks'], cwd=root, capture_output=True, text=True)
    assert result.returncode == 1 and 'FAIL: inheritance' in result.stdout and 'PASS' not in result.stdout, result
    (root / 'Patches/a.patch').write_text('changed')
    result = subprocess.run(['bash', 'Build/build.sh', 'checks'], cwd=root, capture_output=True, text=True)
    assert result.returncode == 1 and 'FAIL: source-before' in result.stdout and 'Changed source' in result.stdout, result
    print('PASS failing build steps')


def main():
    with tempfile.TemporaryDirectory(prefix='build-contract-') as directory:
        folder = Path(directory).resolve()
        for name in ('branches', 'engine', 'build', 'packages', 'suite'):
            (folder / name).mkdir()
        inheritance(folder / 'branches')
        engine(folder / 'build', folder / 'engine')
        packages(folder / 'build', folder / 'packages')
        stages(folder / 'build')
        if sys.platform == 'linux':     # Upstream's tests, and so the tool that runs them, support only Linux.
            upstream(folder / 'build', folder / 'suite')
        build(folder / 'build')


if __name__ == '__main__':
    main()
