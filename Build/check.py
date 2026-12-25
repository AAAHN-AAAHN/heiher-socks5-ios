#!/usr/bin/env python3
"""Source identity, branch inheritance, native patches, declared checks and the packaged app."""
from functools import cache
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import signal
import subprocess
import sys
import time
import zipfile

from repository import FEATURES, MANIFEST, PARENTS, ROOT, document, git, lineage, require, stamp, tree

CONFIG = json.loads((ROOT / FEATURES).read_bytes())
UPSTREAM = json.loads((ROOT / 'Build/upstream.json').read_bytes())
FRAMEWORK = ROOT / 'HevSocks5Server.xcframework'
OUT = ROOT / 'artifacts' / CONFIG['name']
CHECK_LIMIT = 1800  # Seconds one declared check may take.
STAGES = ('source', 'native', 'host', 'apple', 'package')


def source(folder, ref):
    """Every tracked file of a commit is in the folder with its exact bytes and mode."""
    for path, entry in tree(folder if (folder / '.git').exists() else ROOT, ref).items():
        require(entry[0] == '160000' or stamp(folder / path) == entry, f'Changed source: {folder / path}')


def inheritance():
    """Each inherited file is its owner's version unless this branch declares the change."""
    branch, refs = lineage(ROOT)
    require(refs['upstream'] == UPSTREAM['upstream_app'], 'Build/upstream.json names another application commit')
    trees = {name: tree(ROOT, ref) for name, ref in refs.items()}
    above = {}
    for name, parents in PARENTS.items():
        above[name] = set(parents).union(*(above[parent] for parent in parents))

    def owners(name, path):
        """The branches that provide a path to name, several if none of them has the changes of the others."""
        found = {origin(parent, path) for parent in PARENTS[name]}
        return found - set().union(*(above[owner] for owner in found))

    @cache
    def origin(name, path):
        """The branch that provides name's version of a path."""
        found = owners(name, path)
        versions = {trees[owner].get(path) for owner in found}
        return min(found) if versions == {trees[name].get(path)} else name

    own = [path for path in sorted(set().union(*trees.values()))
           if not document(path) and path not in (MANIFEST, FEATURES) and origin(branch, path) == branch]
    for path, parent in CONFIG.get('takes', {}).items():
        require(path in own and parent in owners(branch, path), f'{parent} does not provide a version of {path} to choose')
        require(trees[branch].get(path) == trees[parent].get(path), f'{path} is not the version of {parent}')
        own.remove(path)
    for path in own:
        require(path.startswith(tuple(CONFIG['owns'])), 'Undeclared change of an inherited file: ' + path)
    for prefix in CONFIG['owns']:
        require(any(path.startswith(prefix) for path in own), 'Unused ownership: ' + prefix)
    for parent in PARENTS[branch]:
        if parent != 'upstream':
            inherited = json.loads(git(ROOT, 'show', f'{refs[parent]}:{FEATURES}'))
            for key in ('patches', 'checks', 'ui'):
                remaining = iter(CONFIG[key])
                require(all(entry in remaining for entry in inherited[key]),
                        f'{key} of {parent} are missing or reordered')
    print(f'PASS: {branch} inherits {", ".join(PARENTS[branch])} and declares {len(own)} own files')


def current():
    """The recorded parents are the heads that a complete clone of origin has now."""
    branch, refs = lineage(ROOT)
    for name in sorted(set(refs) - {branch, 'upstream'}):
        head = git(ROOT, 'rev-parse', 'refs/remotes/origin/' + name).decode().strip()
        require(head == refs[name], f'{branch} inherits {refs[name]} of {name}, not its head {head}')
    print('PASS: every recorded parent is the current head')


def composition():
    """The committed framework, declared patches and Xcode project agree with the files."""
    baseline = json.loads((ROOT / 'Build/baseline-framework.json').read_bytes())
    require(baseline['sources'] == UPSTREAM['sources'], 'The committed framework has other engine sources')
    files = {str(path.relative_to(FRAMEWORK)): hashlib.sha256(path.read_bytes()).hexdigest()
             for path in FRAMEWORK.rglob('*') if path.is_file()}
    require(files == baseline['files'], 'The committed framework differs from its record')
    patches = {path.name for path in (ROOT / 'Patches').glob('*')}
    require(patches == {patch['file'] for patch in CONFIG['patches']}, 'Undeclared or missing patch')
    for check in CONFIG['checks']:
        require(check['stage'] in STAGES, f'Unknown stage of {check["name"]}: {check["stage"]}')
    for key in ('checks', 'ui'):
        names = [entry['name'] for entry in CONFIG[key]]
        require(len(names) == len(set(names)), 'Duplicate name in ' + key)
    project = (ROOT / 'Socks5.xcodeproj/project.pbxproj').read_text()
    objects = re.findall(r'^\s*([A-F0-9]{24}) /\*.*?\*/ = \{', project, re.M)
    require(len(objects) == len(set(objects)), 'Duplicate Xcode object')
    for path in (ROOT / 'Socks5').rglob('*.swift'):
        text = path.read_bytes()
        require(f'/* {path.name} in Sources */' in project, 'Not compiled: ' + path.name)
        require(text.isascii() and not re.search(rb'[\t\r]| $', text, re.M), 'Swift source format: ' + path.name)
    print('PASS: framework record, patches, checks and Xcode project')


def engine(core):
    """The engine repositories are exactly the pinned commits, apart from build output."""
    generated = ('bin/', 'build/', 'HevSocks5Server.xcframework/', 'HevTaskSystem.xcframework/')
    for folder, sha in UPSTREAM['sources'].items():
        repository = core / folder
        require(git(repository, 'rev-parse', 'HEAD').decode().strip() == sha, f'{repository} is not at {sha}')
        source(repository, sha)
        for path in git(repository, 'ls-files', '--others', '-z').decode().split('\0'):
            require(not path or path.startswith(generated), f'Unexpected engine file: {repository / path}')
    print('PASS: engine sources are the pinned commits')


def apply(core):
    engine(core)
    for patch in CONFIG['patches']:
        git(core / patch['repository'], 'apply', '--whitespace=error-all', str(ROOT / 'Patches' / patch['file']))
        print('Applied', patch['file'])


def reverse(core):
    for patch in reversed(CONFIG['patches']):
        git(core / patch['repository'], 'apply', '-R', str(ROOT / 'Patches' / patch['file']))
    engine(core)


def formatting(core):
    formatter = shutil.which('clang-format-18') or shutil.which('clang-format')
    require(formatter is not None, 'Install clang-format 18')
    version = subprocess.check_output([formatter, '--version'], text=True)
    require(' version 18.' in version, 'clang-format 18 is required, found ' + version.strip())
    for folder in UPSTREAM['sources']:
        changed = git(core / folder, 'ls-files', '--modified', '--others', '--exclude-standard',
                      '-z', '--', '*.c', '*.h').decode().split('\0')
        for path in filter(None, sorted(set(changed))):
            formatted = subprocess.check_output([formatter, path], cwd=core / folder)
            require(formatted == (core / folder / path).read_bytes(), f'Upstream C format: {folder}/{path}')
            print('Formatted', f'{folder}/{path}')


def run(stage, mode=''):
    """Run the declared checks of a stage, keep each complete log and report every failure and every test that cannot run here."""
    product = ROOT / '.build' / CONFIG['name']
    values = {'mode': mode, 'core': ROOT / '.build/core', 'app': product / 'Socks5.xcarchive/Products/Applications/Socks5.app'}
    failed = []
    for check in CONFIG['checks']:
        if check['stage'] != stage:
            continue
        name = check['name'] + ('-' + mode if mode else '')
        out, log = OUT / name, OUT / (name + '.log')
        shutil.rmtree(out, ignore_errors=True)
        out.mkdir(parents=True)
        command = [part.format(out=out, **values) for part in check['command']]
        started = time.monotonic()
        with log.open('wb') as stream:
            process = subprocess.Popen(command, cwd=ROOT, stdout=stream, stderr=subprocess.STDOUT,
                                       start_new_session=True)
            try:
                result = process.wait(CHECK_LIMIT)
            except subprocess.TimeoutExpired:
                result = f'no result after {CHECK_LIMIT} s'
            finally:    # Also when the build is stopped, because a check has a process group of its own.
                if process.poll() is None:
                    os.killpg(process.pid, signal.SIGKILL)
                    process.wait()
        lines = log.read_text(errors='replace').splitlines()
        missing = [line for line in lines if line.startswith('NOT RUN')]
        state = 'FAIL' if result else 'NOT RUN' if missing and missing == lines else 'PASS'
        print('\n'.join([f'{state} {name} ({time.monotonic() - started:.0f} s)', *missing]), flush=True)
        if result:
            failed.append(name)
            print('\n'.join(lines[-150:]), f'\nEnd of {log}: {result}', flush=True)
    require(not failed, f'{stage} checks: ' + ', '.join(failed))


def includes(actual, wanted):
    if isinstance(wanted, dict):
        return isinstance(actual, dict) and all(includes(actual.get(key), value) for key, value in wanted.items())
    return actual == wanted


def output(*command):
    return subprocess.check_output(list(map(str, command)), text=True)


def package(archive):
    """The archived app has the declared resources, permissions, version and target, and matching symbols."""
    app = archive / 'Products/Applications/Socks5.app'
    info = plistlib.loads((app / 'Info.plist').read_bytes())
    declared = ROOT / 'Socks5/Info.plist'
    wanted = plistlib.loads(declared.read_bytes()) if declared.exists() else {}
    for key in info:
        require(key in wanted or not (key.endswith('UsageDescription') or key == 'UIBackgroundModes'),
                'Undeclared permission: ' + key)
    wanted.update(CFBundleIdentifier='hev.Socks5', CFBundleShortVersionString='3.0.0', CFBundleVersion='1',
                  MinimumOSVersion='17.2')
    for key, value in wanted.items():
        require(includes(info.get(key), value), f'Packaged {key}: {info.get(key)!r}')
    for path in (ROOT / 'Socks5').rglob('*'):
        if path.is_file() and path.suffix not in ('.swift', '.plist') and '.xcassets' not in str(path):
            require((app / path.name).read_bytes() == path.read_bytes(), 'Packaged resource differs: ' + path.name)
    require(not [path for path in app.rglob('*') if path.suffix in ('.appex', '.framework', '.dylib')],
            'Unexpected code in the app')
    binary = app / 'Socks5'
    build = output('xcrun', 'vtool', '-show-build', binary)
    require(output('lipo', '-archs', binary).split() == ['arm64'] and 'platform IOS\n' in build
            and 'minos 17.2\n' in build and re.search(r'sdk 27\.', build), 'Unexpected target:\n' + build)
    require(subprocess.run(['codesign', '-d', binary], capture_output=True).returncode != 0, 'The app is signed')
    symbols = archive / 'dSYMs/Socks5.app.dSYM/Contents/Resources/DWARF/Socks5'
    identities = [output('xcrun', 'dwarfdump', '--uuid', path).split()[1] for path in (binary, symbols)]
    require(identities[0] == identities[1], f'The app and its symbols differ: {identities}')
    print('commit', output('git', '-C', ROOT, 'rev-parse', 'HEAD').strip())
    for folder, sha in UPSTREAM['sources'].items():
        print('engine', folder, sha)
    for patch in CONFIG['patches']:
        print('patch', patch['file'], hashlib.sha256((ROOT / 'Patches' / patch['file']).read_bytes()).hexdigest())
    print('app', info['DTSDKName'], info['DTXcodeBuild'], 'UUID', identities[0])


def ipa(path, app):
    """The IPA contains exactly the files of the archived app, with their bytes and permissions."""
    wanted = {'Payload/Socks5.app/' + str(file.relative_to(app)): (file.read_bytes(), file.stat().st_mode)
              for file in app.rglob('*') if file.is_file()}
    with zipfile.ZipFile(path) as payload:
        entries = [entry for entry in payload.infolist() if not entry.is_dir()]
        found = {entry.filename: (payload.read(entry), entry.external_attr >> 16) for entry in entries}
    require(len(entries) == len(found) and found == wanted, 'The IPA differs from the archived app')
    print(f'PASS: {len(found)} packaged files')


if __name__ == '__main__':
    signal.signal(signal.SIGTERM, lambda *_: sys.exit('FAIL: stopped'))
    command, arguments = sys.argv[1], sys.argv[2:]
    if command == 'name':
        require(re.fullmatch('[a-z][a-z-]*', CONFIG['name']), 'Invalid composition name')
        print(CONFIG['name'])
    elif command == 'source':
        source(Path(arguments[0]).resolve(), arguments[1])
    elif command == 'run':
        run(*arguments)
    elif command in ('inheritance', 'current', 'composition'):
        {'inheritance': inheritance, 'current': current, 'composition': composition}[command]()
    else:
        {'engine': engine, 'apply': apply, 'reverse': reverse, 'format': formatting,
         'package': package, 'ipa': ipa}[command](*map(Path, arguments))
