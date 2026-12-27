#!/usr/bin/env python3
"""Build/check.py accepts valid repositories and rejects each damaged input for its own reason."""
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import select
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
import zipfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'Build'))
sys.dont_write_bytecode = True
from repository import PARENTS, execute  # noqa: E402
import ui_tests  # noqa: E402

IDENTITY = ['-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid', '-c', 'commit.gpgsign=false']
LOG = {'name': 'tcp', 'stage': 'native', 'command': ['true']}
ENDLESS = ['sh', '-c', 'sleep 99 & echo $!; wait']


def git(root, *args):
    return subprocess.run(['git', '-C', str(root), *IDENTITY, *args], check=True, capture_output=True, text=True).stdout.strip()


def require_end(output):
    """The process whose number was printed, a child of the command, ends too."""
    for _ in range(90):
        try:
            os.kill(int(re.search(r'^\d+', output, re.M)[0]), 0)
        except ProcessLookupError:
            return
        time.sleep(0.1)
    raise SystemExit('FAIL: a process outlives its end:\n' + output)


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


def stand_ins(folder, answers):
    """The environment in which shell scripts answer for the tools that are missing here or take long."""
    folder.mkdir()
    for name, answer in answers.items():
        (folder / name).write_text(f'#!/bin/sh\n{answer}\n')
        (folder / name).chmod(0o755)
    return os.environ | {'PATH': f'{folder}:{os.environ["PATH"]}'}


def expect(name, root, reason, *arguments, **environment):
    """The checker succeeds, or fails with exactly this kind of reason."""
    result = subprocess.run([sys.executable, str(root / 'Build/check.py'), *map(str, arguments)],
                            capture_output=True, text=True, env={**os.environ, 'PYTHONDONTWRITEBYTECODE': '1', **environment})
    if (result.returncode != 0) != bool(reason) or reason not in result.stderr:
        raise SystemExit(f'FAIL: {name}: exit {result.returncode}\n{result.stdout}\n{result.stderr}')
    print('PASS', name)
    return result.stdout


class Repository:
    """Every branch of the real structure, each adding one file, and three edits of one shared file."""
    changes = {
        'main': {'Build/check.py': (ROOT / 'Build/check.py').read_text(), 'Build/repository.py': (ROOT / 'Build/repository.py').read_text(),
                 'Build/upstream.json': '{"upstream_app": "%s", "sources": {}}'},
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
                if name == 'main':
                    self.files[name]['Build/upstream.json'] %= self.heads['upstream']
                self.heads[name] = self.commit(name)

    def inherit(self, name):
        merged = {}
        for parent in PARENTS[name]:
            merged |= {path: data for path, data in self.files[parent].items() if path not in merged
                       or data != self.files['main'].get(path)}
        return merged

    def commit(self, name, files=None, owns=None, takes=None, checks=(LOG,), parents=None, merge=None):
        parents = {parent: self.heads[parent] for parent in PARENTS[name]} if parents is None else parents
        features = {'name': 'fixture', 'patches': [], 'ui': [], 'checks': list(checks),
                    'owns': sorted(self.changes[name]) if owns is None else owns, 'takes': takes or {}}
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
    files, merged = fixture.files[background], fixture.files[release]
    chosen = {'files': merged | {'Socks5/App.swift': 'background'}, 'owns': [], 'takes': {'Socks5/App.swift': background}}
    newer = fixture.commit('feature/udp-compat', fixture.files['feature/udp-compat'] | {'Patches/udp.patch': 'newer'})
    cases = [
        ('changed parent file', background, {'files': files | {'Patches/udp.patch': 'other'}}, 'Undeclared change of an inherited file: Patches/udp.patch'),
        ('removed parent file', background, {'files': {k: v for k, v in files.items() if k != 'LICENSE'}}, 'Undeclared change of an inherited file: LICENSE'),
        ('undeclared new file', background, {'owns': ['Socks5/App.swift']}, 'Undeclared change of an inherited file: Socks5/Background.swift'),
        ('stale ownership', background, {'owns': ['Socks5/', 'Tests/']}, 'Unused ownership: Tests/'),
        ('lost parent check', background, {'checks': ()}, 'checks of feature/udp-compat are missing or reordered'),
        ('undeclared merge of two changes', release, {'owns': []}, 'Undeclared change of an inherited file: Socks5/App.swift'),
        ('version of one parent', release, chosen, ''),
        ('older version of a chosen file', release, chosen | {'files': merged | {'Socks5/App.swift': 'app'}}, 'Socks5/App.swift is not the version of feature/background'),
        ('version that both parents changed', release, chosen | {'files': merged | {'Socks5/App.swift': 'app'}, 'takes': {'Socks5/App.swift': 'feature/app-icon'}},
         'feature/app-icon does not provide a version of Socks5/App.swift to choose'),
        ('version that a later parent changed', release, {'files': merged | {'Socks5/Server.swift': 'server'}, 'takes': {'Socks5/Server.swift': 'feature/server-control'}},
         'feature/server-control does not provide a version of Socks5/Server.swift to choose'),
        ('choice without a conflict', release, chosen | {'takes': {'Socks5/Icon.png': 'feature/app-icon'}},
         'feature/app-icon does not provide a version of Socks5/Icon.png to choose'),
        ('older version of a file', release, {'files': merged | {'Socks5/Server.swift': 'server'}}, 'Undeclared change of an inherited file: Socks5/Server.swift'),
        ('other application commit', 'main', {'files': fixture.files['main'] | {'Build/upstream.json': json.dumps(
            {'upstream_app': fixture.heads['main'], 'sources': {}})}}, 'names another application commit'),
        ('unmerged parent', background, {'merge': [fixture.heads['main']]}, 'is not merged into HEAD'),
        ('other parents', background, {'parents': {'main': fixture.heads['main']}}, 'Unexpected identity or parents'),
        ('two versions of an ancestor', release, {'parents': {name: fixture.heads[name] for name in PARENTS[release]}
                                                  | {'feature/udp-compat': newer}}, 'Parents inherit different commits of feature/udp-compat'),
    ]
    for name, branch, change, reason in cases:
        fixture.commit(branch, **change)
        expect(name, root, reason, 'inheritance')
    git(root, 'reset', '-q', '--hard', fixture.heads[background])
    for name, head in fixture.heads.items():
        git(root, 'update-ref', 'refs/remotes/origin/' + name, head)
    expect('current parents', root, '', 'current')
    git(root, 'update-ref', 'refs/remotes/origin/feature/udp-compat', newer)
    expect('parent with a newer head', root, 'not its head ' + newer, 'current')


def composition(root):
    """The framework, the declared patches and names, the project and the Swift files must agree."""
    library, project, text = 'HevSocks5Server.xcframework/library.a', 'Socks5.xcodeproj/project.pbxproj', 'import SwiftUI\n'
    record = {'sources': {'.': 40 * '1'}, 'files': {'library.a': hashlib.sha256(b'library').hexdigest()}}
    features = {'name': 'fixture', 'patches': [{'repository': '.', 'file': 'a.patch'}], 'checks': [LOG], 'ui': []}
    entry = 'build = {isa = PBXBuildFile; fileRef = swift; };'
    contents = """{ rootObject = project; objects = {
        project = {isa = PBXProject; targets = (app); mainGroup = group;};
        app = {isa = PBXNativeTarget; productType = "com.apple.product-type.application"; name = Socks5; buildPhases = (sources);};
        sources = {isa = PBXSourcesBuildPhase; files = (build);};
        group = {isa = PBXGroup; sourceTree = "<group>"; children = (sub);};
        sub = {isa = PBXGroup; sourceTree = "<group>"; path = Socks5; children = (swift);};
        swift = {isa = PBXFileReference; path = MainApp.swift; sourceTree = "<group>";};
        BUILD_ENTRY
    }; }""".replace('BUILD_ENTRY', entry)
    good = {path: (ROOT / path).read_text() for path in ('Build/check.py', 'Build/repository.py')}
    good |= {'Build/upstream.json': json.dumps(record), 'Build/baseline-framework.json': json.dumps(record), library: 'library',
             'Build/features.json': json.dumps(features), 'Patches/a.patch': 'patch', 'Socks5/MainApp.swift': text,
             project: contents}
    for name, change, reason, command in [
            ('composition', {}, '', 'composition'),
            ('framework of other sources', {'Build/upstream.json': '{"sources": {}}'}, 'has other engine sources', 'composition'),
            ('changed framework', {library: 'other'}, 'differs from its record', 'composition'),
            ('undeclared patch', {'Patches/b.patch': 'patch'}, 'Undeclared or missing patch', 'composition'),
            ('unknown stage', {'Build/features.json': json.dumps(features | {'checks': [LOG | {'stage': 'nativ'}]})},
             'Unknown stage of tcp: nativ', 'composition'),
            ('repeated name', {'Build/features.json': json.dumps(features | {'checks': [LOG, LOG]})}, 'Duplicate name in checks', 'composition'),
            ('repeated object', {project: contents.replace(entry, 2 * entry)}, 'Duplicate Xcode object', 'composition'),
            ('file outside the project', {'Socks5/App.swift': text}, 'Not compiled: Socks5/App.swift', 'composition'),
            ('file outside the sources', {project: contents.replace('files = (build)', 'files = ()')}, 'Not compiled: Socks5/MainApp.swift', 'composition'),
            ('wrong relative source path', {project: contents.replace('path = MainApp.swift', 'path = Elsewhere/MainApp.swift')},
             'Not compiled: Socks5/MainApp.swift', 'composition'),
            ('duplicate build membership', {project: contents.replace('files = (build)', 'files = (build, build)')},
             'Duplicate Xcode source path', 'composition'),
            ('wrong target phase', {project: contents.replace('buildPhases = (sources)', 'buildPhases = ()')},
             'Expected one Socks5 sources build phase', 'composition'),
            ('Swift format', {'Socks5/MainApp.swift': text + '\t\n'}, 'Swift source format: Socks5/MainApp.swift', 'composition'),
            ('composition name', {'Build/features.json': json.dumps(features | {'name': '../name'})}, 'Invalid composition name', 'name')]:
        shutil.rmtree(root)
        for path, data in (good | change).items():
            (root / path).parent.mkdir(parents=True, exist_ok=True)
            (root / path).write_text(data)
        git(root, 'init', '-q')
        git(root, 'add', '-A')
        # Untracked Swift under Socks5 must not count as an application input.
        (root / 'Socks5/Untracked.swift').write_text('untracked')
        expect(name, root, reason, command)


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
    expect('C format', root, '', 'format', core)
    main.write_text('int start (void) ;\n')
    expect('other C format', root, 'Upstream C format: ./src/main.c', 'format', core)
    main.write_text('int start(void);\n')
    formatter = root.parent / 'formatter/clang-format-18'
    formatter.parent.mkdir()
    expect('no formatter', root, 'Install clang-format 18', 'format', core, PATH=str(formatter.parent))
    formatter.write_text('#!/bin/sh\necho clang-format version 19.1.0\n')
    formatter.chmod(0o755)
    expect('other formatter', root, 'clang-format 18 is required', 'format', core, PATH=f'{formatter.parent}:{os.environ["PATH"]}')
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
    checks += [{'name': name, 'stage': 'source', 'command': [sys.executable, '-c', f'print({text!r})']}
               for name, text in (('absent', 'NOT RUN: no Linux'), ('partial', 'PASS: one\nNOT RUN: two'))]
    (root / 'Build/features.json').write_text(json.dumps({'name': 'fixture', 'patches': [], 'checks': checks}))
    shown = expect('stage without a run', root, '', 'run', 'source')
    assert 'NOT RUN absent' in shown and 'PASS partial' in shown and shown.count('\nNOT RUN: ') == 2, shown
    expect('passing stage', root, '', 'run', 'host')
    shown = expect('failing stage', root, 'native checks: bad-splice', 'run', 'native', 'splice')
    assert 'FAIL bad-splice' in shown and 'PASS last-splice' in shown and shown.count('argument') == 1
    assert str(root / '.build/core') in shown and str(root / 'artifacts/fixture/bad-splice') in shown
    checker, text = root / 'Build/check.py', (root / 'Build/check.py').read_text()
    checker.write_text(text.replace('CHECK_LIMIT = 1800', 'CHECK_LIMIT = 1'))
    checks = [{'name': 'endless', 'stage': 'host', 'command': ENDLESS}]
    (root / 'Build/features.json').write_text(json.dumps({'name': 'fixture', 'patches': [], 'checks': checks}))
    shown = expect('check without an end', root, 'host checks: endless', 'run', 'host')
    assert 'no result after 1 s' in shown
    require_end(shown)
    checker.write_text(text)
    log = root / 'artifacts/fixture/endless.log'
    log.unlink()
    process = subprocess.Popen([sys.executable, str(checker), 'run', 'host'], stderr=subprocess.PIPE, text=True)
    while process.poll() is None and not (log.exists() and log.read_text()):
        time.sleep(0.05)
    process.terminate()
    assert process.communicate(timeout=9)[1] == 'FAIL: stopped\n' and process.returncode == 1
    require_end(log.read_text())
    print('PASS stopped check')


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
                               ('retry other failure', [[old, new, ran], [many[0], alone]], unexpected),
                               ('zero tests', [['Ran 0 tests in 1s', 'OK']], 'did not run completely'),
                               ('frequent failure', [[old, new, ran], [alone], [alone], [new, alone]], unexpected),
                               ('many failures', [[old, *many, ran]], "failed: ['test_new0', 'test_new1', 'test_new2', 'test_new3']"),
                               ('stale declaration', [[ran, 'OK']], "failed: [], declared but passed: ['test_old']"),
                               ('skipped test', [[old, ran, 'FAILED (failures=1, skipped=1)']], 'did not run completely'),
                               ('module that cannot be loaded', [[old, ran, 'ERROR: functional.b (unittest.loader._FailedTest.functional.b)']],
                                'did not run completely'),
                               ('failed cleanup', [[ran, 'Traceback (most recent call last):']], 'did not run completely'),
                               ('stopped suite', [[old]], 'did not run completely')]:
        (core / 'calls').unlink(missing_ok=True)
        for number, lines in enumerate(runs, 1):
            (core / f'run{number}').write_text(''.join(line + '\n' for line in lines))
        suite.write_text(f'#!/bin/sh\necho "$*" >> "{core}/calls"\nrun="{core}/run$(wc -l < "{core}/calls" | tr -d " ")"\n'
                         'cat "$run"\n! grep -Eq "^(FAIL|ERROR|Traceback)" "$run"\n')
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


def archive(root, folder):
    """The archived app has the declared content, target and symbols and no signature. Stand-ins answer for Apple's tools."""
    path, tools = folder / 'Socks5.xcarchive', folder / 'tools'
    app, symbols = path / 'Products/Applications/Socks5.app', path / 'dSYMs/Socks5.app.dSYM/Contents/Resources/DWARF'
    for name, answer in (('xcrun', 'case $1 in vtool) cat "${0%/*}/build" ;; *) cat "$3" ;; esac'), ('lipo', 'echo arm64'),
                         ('codesign', 'test -e "$2.signature"')):
        (tools / name).parent.mkdir(exist_ok=True)
        (tools / name).write_text('#!/bin/sh\n' + answer + '\n')
        (tools / name).chmod(0o755)
    (root / 'Socks5').mkdir(exist_ok=True)
    (root / 'Socks5/sound.wav').write_text('sound')
    info = {'CFBundleIdentifier': 'hev.Socks5', 'CFBundleShortVersionString': '3.0.0', 'CFBundleVersion': '1',
            'MinimumOSVersion': '17.2', 'DTSDKName': 'iphoneos27.1', 'DTXcodeBuild': '27A1'}
    target = ' platform {}\n    minos {}\n      sdk {}\n'
    good = {app / 'Info.plist': info, app / 'Socks5': 'UUID: A', app / 'sound.wav': 'sound', symbols / 'Socks5': 'UUID: A',
            tools / 'build': target.format('IOS', '17.2', '27.1')}
    for name, change, reason in [
            ('archived app', {}, ''),
            ('other version', {app / 'Info.plist': info | {'CFBundleShortVersionString': '2.0.0'}}, 'Packaged CFBundleShortVersionString'),
            ('undeclared permission', {app / 'Info.plist': info | {'NSCameraUsageDescription': 'x'}}, 'Undeclared permission'),
            ('changed resource', {app / 'sound.wav': 'other'}, 'Packaged resource differs: sound.wav'),
            ('inserted code', {app / 'PlugIns/x.appex': 'x'}, 'Unexpected code in the app'),
            ('Simulator app', {tools / 'build': target.format('IOSSIMULATOR', '17.2', '27.1')}, 'Unexpected target'),
            ('other minimum system', {tools / 'build': target.format('IOS', '17.20', '27.1')}, 'Unexpected target'),
            ('other SDK', {tools / 'build': target.format('IOS', '17.2', '26.4')}, 'Unexpected target'),
            ('signed app', {app / 'Socks5.signature': ''}, 'The app is signed'),
            ('symbols of another build', {symbols / 'Socks5': 'UUID: B'}, 'The app and its symbols differ')]:
        shutil.rmtree(path, ignore_errors=True)
        for file, data in (good | change).items():
            file.parent.mkdir(parents=True, exist_ok=True)
            file.write_bytes(plistlib.dumps(data) if isinstance(data, dict) else data.encode())
        expect(name, root, reason, 'package', path, PATH=f'{tools}:{os.environ["PATH"]}')


def build(root):
    """A failing step ends the build with its output; earlier results are never reported as new."""
    shutil.copy(ROOT / 'Build/build.sh', root / 'Build/build.sh')
    git(root, 'add', '-A')
    git(root, 'commit', '-q', '-m', 'Build')
    result = subprocess.run(['bash', 'Build/build.sh', 'checks'], cwd=root, capture_output=True, text=True)
    assert result.returncode == 1 and 'FAIL: inheritance' in result.stdout and 'PASS' not in result.stdout, result
    product = root / '.build/fixture'
    product.mkdir(parents=True)
    (product / 'commit').write_text(git(root, 'rev-parse', 'HEAD^') + '\n')
    result = subprocess.run(['bash', 'Build/build.sh', 'ipa'], cwd=root, capture_output=True, text=True)
    assert result.returncode == 1 and 'The product stage has not passed for' in result.stdout, result
    (root / 'Patches/a.patch').write_text('changed')
    result = subprocess.run(['bash', 'Build/build.sh', 'checks'], cwd=root, capture_output=True, text=True)
    assert result.returncode == 1 and 'FAIL: source-before' in result.stdout and 'Changed source' in result.stdout, result
    print('PASS failing build steps')


def steps(root):
    """A complete run takes every step in its order. Stand-ins answer for the checker, make and the Apple and archive tools."""
    environment = stand_ins(root.parent / 'tools', {
        'make': 'echo "make $*"', 'shasum': '', 'zip': ': > "$2"',
        'unzip': 'mkdir -p "$4/HevSocks5Server.xcframework/committed"',
        'ditto': 'case $1 in -c) : > "$5" ;; *) cp -R "$1" "$2" ;; esac',
        'xcodebuild': 'echo "$*"\n[ "$(ls "${3%/*}/HevSocks5Server.xcframework")" = patched ] || exit\n'
                      'while [ "$1" != -archivePath ]; do shift; done\nmkdir -p "$2/Products/Applications/Socks5.app"'})
    scripts = ('Build/check_documentation.py', 'Tests/documentation_contract.py', 'Tests/build_contract.py',
               'Tests/tcp_smoke_contract.py', 'Tests/upstream_tests.py')
    checker = ("import os, sys\nprint('fixture' if sys.argv[1] == 'name' else ' '.join(['check', *sys.argv[1:]]))\n"
               "sys.exit(' '.join(sys.argv[1:]) == os.environ.get('FAILING'))\n")
    commit(root, {'Build/check.py': checker, 'Build/build.sh': (ROOT / 'Build/build.sh').read_text(), '.gitignore': '.build/\nartifacts/\n',
                  **dict.fromkeys(scripts, '')})
    core, logs = root / '.build/core', root / 'artifacts/fixture'
    (core / '.git').mkdir(parents=True)
    (core / 'build-apple.sh').write_text('#!/bin/sh\nmkdir -p HevSocks5Server.xcframework/patched\n')
    (core / 'build-apple.sh').chmod(0o755)
    modes = [['engine-' + mode, *['upstream-tests-' + mode] * (sys.platform == 'linux'), 'check run native ' + mode]
             for mode in ('splice', 'buffered') if mode == 'buffered' or sys.platform == 'linux']
    wanted = {'checks': ['inheritance', 'composition', 'documents', 'document-contract', 'build-contract', 'smoke-contract',
                         'engine-patches', 'engine-format', 'check run source', *sum(modes, []), 'check run host', 'engine-clean',
                         'engine-restored'],
              'product': ['engine-patches', 'framework', 'engine-restored', 'check run apple', 'product-source', 'archive', 'package',
                          'check run package'],
              'ipa': ['pack']}
    logs.mkdir(parents=True)
    (logs / 'Socks5-old-unsigned.ipa').write_text('earlier result')
    result = subprocess.run(['bash', 'Build/build.sh', *wanted], cwd=root, capture_output=True, text=True, env=environment)
    found = [re.sub(r'^\d\d:\d\d:\d\d ', '', line) for line in result.stdout.splitlines()]
    assert found[:-1] == ['source-before', *sum(wanted.values(), []), 'source-after'] and found[-1].startswith('PASS: fixture '), result
    for name, command in (('inheritance', 'inheritance'), ('composition', 'composition'), ('engine-format', 'format'), ('engine-restored', 'reverse'),
                          ('product-source', 'source'), ('package', 'package'), ('pack', 'ipa'), ('source-after', 'source')):
        assert f'check {command}' in (logs / (name + '.log')).read_text(), name
    assert (logs / 'framework.log').read_text() == 'make clean\n', 'The framework contains objects of an earlier build'
    assert 'SWIFT_TREAT_WARNINGS_AS_ERRORS=YES' in (logs / 'archive.log').read_text()
    assert [path.name for path in logs.glob('*.ipa')] == ['Socks5-fixture-unsigned.ipa']
    print('PASS every step of a complete build')
    for stage, reason in (('product', 'check run package'), ('ipa', 'The product stage has not passed for')):
        result = subprocess.run(['bash', 'Build/build.sh', stage], cwd=root, capture_output=True, text=True,
                                env=environment | {'FAILING': 'run package'})
        assert result.returncode == 1 and reason in result.stdout, result
    print('PASS no package of a product that failed its last check')
    (root / scripts[0]).write_text('import time\ntime.sleep(99)\n')
    git(root, 'commit', '-q', '-a', '-m', 'Endless step')
    log = logs / 'documents.log'
    signal.signal(signal.SIGINT, signal.default_int_handler)    # A step of the build itself starts with this signal ignored.
    for stop, number in ((os.killpg, signal.SIGINT), (os.kill, signal.SIGTERM)):
        log.unlink()
        reader, writer = os.pipe()  # Every process of the build keeps the pipe open as long as it lives.
        process = subprocess.Popen(['bash', 'Build/build.sh', 'checks'], cwd=root, start_new_session=True, stdout=subprocess.DEVNULL,
                                   pass_fds=[writer])
        os.close(writer)
        while process.poll() is None and not log.exists():
            time.sleep(0.05)
        stop(process.pid, number)
        process.wait(9)
        assert select.select([reader], [], [], 9)[0], f'A step outlives the build that {number.name} stops'
        os.close(reader)
    print('PASS interrupted build')


def simulator(folder):
    """The UI runner accepts only a run in which every test method has passed, and ends what hangs."""
    (folder / 'attachments').mkdir()
    (folder / 'attachments/manifest.json').write_text('[]')
    for passed, failed, skipped in ((2, 0, 0), (1, 0, 0), (3, 0, 0), (2, 1, 0), (1, 0, 1)):
        summary = json.dumps({'passedTests': passed, 'failedTests': failed, 'skippedTests': skipped})
        ui_tests.output = lambda *command, **options: summary
        assert ui_tests.results(folder, 2) == ((passed, failed, skipped) == (2, 0, 0)), summary
    # One readiness deadline covers partial writes, not merely the first byte.
    reader, writer = os.pipe()
    with os.fdopen(reader, 'rb') as stream, os.fdopen(writer, 'wb') as sender:
        sender.write(b'{"env":'); sender.flush()
        before = time.monotonic()
        assert ui_tests.readiness_line(stream, limit=0.1) == b''
        assert time.monotonic() - before < 2
        sender.write(b' {}}\n'); sender.flush()
        assert ui_tests.readiness_line(stream, limit=0.1) == b' {}}'
    print('PASS partial readiness line deadline')
    # Distinct names that sanitize identically must preserve both payloads and original manifest.
    manifest = [{'attachments': [{'exportedFileName': 'one.png', 'suggestedHumanReadableName': 'a/b.png'},
                                  {'exportedFileName': 'two.png', 'suggestedHumanReadableName': 'a?b.png'}]}]
    (folder / 'attachments/manifest.json').write_text(json.dumps(manifest))
    (folder / 'attachments/one.png').write_bytes(b'one')
    (folder / 'attachments/two.png').write_bytes(b'two')
    ui_tests.output = lambda *command, **options: json.dumps({'passedTests': 2, 'failedTests': 0, 'skippedTests': 0})
    assert ui_tests.results(folder, 2)
    names = json.loads((folder / 'attachment-names.json').read_text())
    assert len(set(names.values())) == 2
    assert (folder / 'attachments' / names['one.png']).read_bytes() == b'one'
    assert (folder / 'attachments' / names['two.png']).read_bytes() == b'two'
    assert json.loads((folder / 'attachments/manifest.json').read_text()) == manifest
    assert json.loads((folder / 'test-summary.json').read_text())['passedTests'] == 2
    print('PASS collision-safe attachment evidence')
    # A command can report success while its child still holds a descriptor and runs in its group.
    reader, writer = os.pipe()
    log = folder / 'orphan.log'
    try:
        try:
            result = execute(['sh', '-c', 'echo $$; sleep 99 & exit 0'], log, 9, pass_fds=[writer])
        finally:
            os.close(writer)
        assert result == 'processes outlive the command', result
        assert select.select([reader], [], [], 9)[0] and os.read(reader, 1) == b'', 'A descendant is still running'
    finally:
        os.close(reader)
        if log.exists() and log.read_text().strip():
            try:
                os.killpg(int(log.read_text().strip()), signal.SIGKILL)
            except ProcessLookupError:
                pass
    print('PASS command with a remaining child is not a success')
    # A host fixture can stop successfully while a descendant still holds a real listener.
    listener = 'import socket,time; s=socket.socket(); s.bind(("127.0.0.1",0)); s.listen(); print(s.getsockname()[1],flush=True); time.sleep(30)'
    command = ('import json,signal,subprocess,sys,time; '
               'child=subprocess.Popen([sys.executable,"-c",sys.argv[1]],stdout=subprocess.PIPE); '
               'port=int(child.stdout.readline()); signal.signal(signal.SIGTERM,lambda *_:sys.exit(0)); '
               'print(json.dumps({"env":{"PID":child.pid,"PORT":port}}),flush=True); time.sleep(30)')
    def listens(port):
        with socket.socket() as connection:
            connection.settimeout(0.2)
            return connection.connect_ex(('127.0.0.1', port)) == 0
    for primary in (False, True):
        pid = port = None
        try:
            try:
                with ui_tests.fixture([sys.executable, '-c', command, listener], folder) as env:
                    pid, port = int(env['TEST_RUNNER_PID']), int(env['TEST_RUNNER_PORT'])
                    assert listens(port), 'The child never listened'
                    if primary:
                        raise ValueError('original test failure')
            except (SystemExit, ValueError) as error:
                if primary:
                    assert isinstance(error, ValueError) and str(error) == 'original test failure', error
                else:
                    assert isinstance(error, SystemExit) and 'fixture processes outlive the command' in str(error), error
            else:
                raise SystemExit('FAIL: fixture with a remaining child was accepted')
            end = time.monotonic() + 3
            while listens(port) and time.monotonic() < end:
                time.sleep(0.02)
            assert not listens(port), 'The fixture child still listens'
        finally:
            if pid is not None and port is not None and listens(port):
                try:
                    os.kill(pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
    print('PASS fixture with a remaining child fails and preserves the original test failure')
    ready = 'import sys; print(\'{"env": {}}\', flush=True); '
    signal.signal(signal.SIGALRM, lambda *_: sys.exit('stopped'))
    for name, function, arguments, reason in [
            ('failed command', ui_tests.run, (folder / 'a.log', 9, 'false'), 'FAIL: a: 1'),
            ('command without an end', ui_tests.run, (folder / 'b.log', 1, *ENDLESS), 'no result after 1 s'),
            ('stopped command', lambda *command: signal.alarm(1) or ui_tests.run(*command), (folder / 'c.log', 9, *ENDLESS), 'stopped'),
            ('fixture that does not start', ui_tests.fixture, ([sys.executable, '-c', ''], folder), 'the fixture is not ready'),
            ('fixture that ends', ui_tests.fixture, ([sys.executable, '-c', ready + 'sys.exit(3)'], folder), 'fixture ended with 3')]:
        try:
            with function(*arguments):
                time.sleep(1)
        except SystemExit as error:
            assert reason in str(error), error
        else:
            raise SystemExit(f'FAIL: {name}')
        print('PASS', name)
    require_end((folder / 'b.log').read_text())
    require_end((folder / 'c.log').read_text())


def screens(root):
    """A complete run on the declared device, with stand-ins for Apple's tools. It never leaves a device behind."""
    runtime = {'name': 'iOS 27.2', 'identifier': 'iOS', 'buildversion': '1', 'isAvailable': True,
               'supportedDeviceTypes': [{'name': name, 'identifier': name} for name in ('iPhone 16', 'iPad (A16)')]}
    log = root.parent / 'simctl.log'
    environment = stand_ins(root.parent / 'apple', {
        'plutil': 'cat "$5"',
        'xcodebuild': 'if [ "$1" = test-without-building ]; then fail="$TEST_FAIL"; fi\nwhile [ $# -gt 1 ]; do [ "$1" != -resultBundlePath ] || mkdir "$2"; shift; done\nexit "${fail:-0}"',
        'xcrun': f'echo "$*" >> "{log}"\ncase $2 in\n'
                 f"list) echo '{json.dumps({'runtimes': [runtime]})}' ;;\n"
                 'create) echo device ;;\nbootstatus) sleep "$DELAY" ;;\nshutdown) exit "$CLEAN_FAIL" ;;\n'
                 'get_app_container) [ "$CONTAINER_FAIL" = 0 ] || exit "$CONTAINER_FAIL"; echo container ;;\n'
                 'get) [ "$EXTRACT_FAIL" = 0 ] || exit "$EXTRACT_FAIL"; echo "{\\"passedTests\\": $PASSED, \\"failedTests\\": 0, \\"skippedTests\\": 0}" ;;\n'
                 'export) mkdir "$7" && echo "[]" > "$7/manifest.json" ;;\nesac'})
    objects = {'project': {'targets': ['app'], 'mainGroup': 'group', 'productRefGroup': 'group'}, 'group': {'children': []},
               'app': {'buildConfigurationList': 'list'}, 'list': {'buildConfigurations': ['debug']}, 'debug': {'buildSettings': {}}}
    entries = [{'name': 'screen', 'tests': 'UITests.swift', 'device': 'iPad (A16)'}, {'name': 'empty', 'tests': '.gitignore'},
               {'name': 'log-only', 'tests': 'UITests.swift', 'verify': ['test', '-f', '{out}/ui-test.log']},
               {'name': 'container-required', 'tests': 'UITests.swift', 'verify': ['test', '{container}', '=', 'container']}]
    head = commit(root, {'Build/ui_tests.py': (ROOT / 'Build/ui_tests.py').read_text(),
                         'Build/repository.py': (ROOT / 'Build/repository.py').read_text(), 'Build/UITestSupport.swift': '',
                         'Build/features.json': json.dumps({'name': 'fixture', 'ui': entries}), 'HevSocks5Server.xcframework/library': '',
                         'Socks5.xcodeproj/project.pbxproj': json.dumps({'rootObject': 'project', 'objects': objects}),
                         'UITests.swift': 'func testScreen() {}\n', '.gitignore': '.build/\nartifacts/\n'})
    product = root / '.build/fixture'
    (product / 'HevSocks5Server.xcframework').mkdir(parents=True)
    device = ['simctl list runtimes --json', 'simctl create Socks5 UI tests iPad (A16) iOS', 'simctl boot device']
    for name, test, built, passed, delay, reason in [
            ('test file without a test', 'empty', head, 0, 0, 'FAIL: no test method in .gitignore'),
            ('product of another commit', 'screen', 'another commit', 1, 0, 'FAIL: the product stage has not passed for ' + head),
            ('complete UI run', 'screen', head, 1, 0, ''),
            ('UI run without a test', 'screen', head, 0, 0, 'FAIL: screen: expected 1 passed tests'),
            ('stopped UI run', 'screen', head, 1, 99, 'FAIL: stopped')]:
        (product / 'commit').write_text(built + '\n')
        log.write_text('')
        process = subprocess.Popen([sys.executable, 'Build/ui_tests.py', test], cwd=root, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                   text=True, env=environment | {'PASSED': str(passed), 'DELAY': str(delay), 'CLEAN_FAIL': '0', 'TEST_FAIL': '0', 'EXTRACT_FAIL': '0'})
        while delay and process.poll() is None and 'bootstatus' not in log.read_text():
            time.sleep(0.05)
        if delay:
            process.terminate()
        result, calls = process.communicate(timeout=30), log.read_text().splitlines()
        assert result[1].strip() == reason and process.returncode == bool(reason), (name, result)
        assert reason or result[0].endswith('PASS: screen: 1 tests\n'), (name, result)
        if reason.startswith(('FAIL: no', 'FAIL: the')):
            assert not calls, calls
        else:
            assert calls[:3] == device and calls[-2:] == ['simctl shutdown device', 'simctl delete device'], calls
        print('PASS', name)

    for name, primary, cleanup, extract, reason in (
            ('cleanup rejects success', '0', '7', '0', 'FAIL: Simulator cleanup:'),
            ('extraction preserves failure', '65', '0', '2', 'FAIL: ui-test: 65'),
            ('cleanup and extraction preserve failure', '65', '7', '2', 'FAIL: ui-test: 65')):
        (product / 'commit').write_text(head + '\n')
        log.write_text('')
        result = subprocess.run([sys.executable, 'Build/ui_tests.py', 'screen'], cwd=root, capture_output=True,
                                text=True, timeout=30, env=environment | {'PASSED': '1', 'DELAY': '0',
                                'CLEAN_FAIL': cleanup, 'TEST_FAIL': primary, 'EXTRACT_FAIL': extract})
        assert result.returncode == 1 and reason in result.stderr, (name, result)
        assert log.read_text().splitlines()[-2:] == ['simctl shutdown device', 'simctl delete device']
        if extract != '0': assert 'Result extraction after test failure:' in result.stdout
        if cleanup != '0': assert 'Simulator cleanup:' in result.stdout
        print('PASS', name)


    for name, test, container_fail, expect_query, fails in (
            ('log verification needs no container', 'log-only', '7', False, False),
            ('container verification rejects query failure', 'container-required', '7', True, True),
            ('container verification uses the queried path', 'container-required', '0', True, False)):
        (product / 'commit').write_text(head + '\n')
        log.write_text('')
        result = subprocess.run([sys.executable, 'Build/ui_tests.py', test], cwd=root, capture_output=True,
                                text=True, timeout=30, env=environment | {'PASSED': '1', 'DELAY': '0',
                                'CLEAN_FAIL': '0', 'TEST_FAIL': '0', 'EXTRACT_FAIL': '0', 'CONTAINER_FAIL': container_fail})
        calls = log.read_text().splitlines()
        assert bool(result.returncode) == fails, (name, result)
        assert any('get_app_container' in call for call in calls) == expect_query, calls
        assert calls[-2:] == ['simctl shutdown device', 'simctl delete device'], calls
        assert fails or 'ui-verify: ok' in result.stdout, result
        print('PASS', name)


def main():
    with tempfile.TemporaryDirectory(prefix='build-contract-') as directory:
        folder = Path(directory).resolve()
        for name in ('branches', 'composition', 'engine', 'build', 'packages', 'archive', 'suite', 'steps', 'ui', 'screens'):
            (folder / name).mkdir()
        inheritance(folder / 'branches')
        composition(folder / 'composition')
        engine(folder / 'build', folder / 'engine')
        packages(folder / 'build', folder / 'packages')
        archive(folder / 'build', folder / 'archive')
        stages(folder / 'build')
        if sys.platform == 'linux':     # Upstream's tests, and so the tool that runs them, support only Linux.
            upstream(folder / 'build', folder / 'suite')
        else:
            print('NOT RUN: the tool for the tests of upstream needs Linux')
        build(folder / 'build')
        steps(folder / 'steps')
        simulator(folder / 'ui')
        screens(folder / 'screens' / 'repository')


if __name__ == '__main__':
    main()
