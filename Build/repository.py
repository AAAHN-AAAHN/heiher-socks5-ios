"""Git access, branch inheritance and logged commands shared by the tools."""
import hashlib
import json
import os
from pathlib import Path
import signal
import subprocess

ROOT = Path(__file__).resolve().parents[1]
MANIFEST = 'docs/documentation.json'
FEATURES = 'Build/features.json'
# Every branch merges its parents. Upstream is the unmodified application commit.
PARENTS = {
    'upstream': [],
    'main': ['upstream'],
    'feature/udp-compat': ['main'],
    'feature/traffic-statistics': ['feature/udp-compat'],
    'feature/background': ['feature/udp-compat'],
    'feature/server-control': ['main'],
    'feature/settings-persistence': ['feature/server-control'],
    'feature/app-icon': ['main'],
    'release/integrated': ['feature/udp-compat', 'feature/traffic-statistics', 'feature/background',
                           'feature/server-control', 'feature/settings-persistence', 'feature/app-icon'],
}


def require(condition, message):
    if not condition:
        raise SystemExit('FAIL: ' + message)


def git(root, *args):
    return subprocess.run(['git', '-C', str(root), *args], check=True, stdout=subprocess.PIPE).stdout


def execute(command, log, limit, **options):
    """Keep the complete output of a command in a log. Return its exit status, or that it has not ended within the limit."""
    with log.open('wb') as stream:
        process = subprocess.Popen(command, stdout=stream, stderr=subprocess.STDOUT, start_new_session=True, **options)
        result = None
        try:
            result = process.wait(limit)
        except subprocess.TimeoutExpired:
            result = f'no result after {limit} s'
        finally:    # The command can leave children behind even after it has ended.
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            else:
                if result == 0:
                    result = 'processes outlive the command'
            process.wait()
        return result


def tree(root, ref):
    """Map each path of a commit to its Git mode and object identity."""
    entries = {}
    for record in git(root, 'ls-tree', '-rz', ref).split(b'\0'):
        if record:
            meta, path = record.split(b'\t', 1)
            mode, _, sha = meta.decode().split()
            entries[os.fsdecode(path)] = (mode, sha)
    return entries


def stamp(path):
    """The mode and identity Git would store for a file, without filters or index flags."""
    if path.is_symlink():
        mode, data = '120000', os.fsencode(os.readlink(path))
    elif path.is_file():
        mode, data = '100755' if path.stat().st_mode & 0o100 else '100644', path.read_bytes()
    else:
        return None
    return mode, hashlib.sha1(b'blob %d\0' % len(data) + data).hexdigest()


def document(path):
    return path == 'README.md' or path.startswith('docs/') and path != MANIFEST


def lineage(root):
    """This branch and its ancestors, each with the one commit that HEAD inherits."""
    refs = {}

    def visit(name, ref, manifest):
        require(refs.setdefault(name, ref) == ref, 'Parents inherit different commits of ' + name)
        require(manifest['branch'] == name and sorted(manifest['parents']) == sorted(PARENTS[name]),
                'Unexpected identity or parents of ' + name)
        for parent, commit in manifest['parents'].items():
            merged = subprocess.run(['git', '-C', str(root), 'merge-base', '--is-ancestor', commit, 'HEAD'])
            require(merged.returncode == 0, f'{commit} of {parent} is not merged into HEAD')
            if parent == 'upstream':
                refs[parent] = commit
            else:
                visit(parent, commit, json.loads(git(root, 'show', f'{commit}:{MANIFEST}')))

    manifest = json.loads((root / MANIFEST).read_bytes())
    require(manifest['branch'] in PARENTS, 'Unknown branch: ' + str(manifest['branch']))
    visit(manifest['branch'], 'HEAD', manifest)
    return manifest['branch'], refs
