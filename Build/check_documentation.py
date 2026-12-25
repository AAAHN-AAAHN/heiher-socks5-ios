#!/usr/bin/env python3
"""Exact parent documents, uniform structure, working references and unchanged frozen code."""
import argparse
import json
from pathlib import Path
import posixpath
import re
import subprocess
from urllib.parse import unquote, urlsplit

from repository import MANIFEST, PARENTS, ROOT, document, git, lineage, require, stamp, tree

HEADINGS = ['Purpose and scope', 'Functional behavior', 'Implementation and ownership',
            'Design rationale and resource cost', 'Verification contract',
            'Operation and limitations', 'Related documents']
PRINCIPLES = 'docs/top-level-principles.md'
PRINCIPLES_SOURCE = '75335d201cb1e541bb153e9899badbc11ccf1973'
REPOSITORY = 'https://github.com/AAAHN-AAAHN/heiher-socks5-ios'
MONTH = '(?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)[a-z]*'
DATE = rf'\b20\d\d[-/.]\d\d?\b|\b\d\d?[-/.]\d\d?[-/.]20\d\d|\b{MONTH}\.? (?:\d\d?,? ?)?20\d\d'
HISTORY = r'(?im)^[#*_\s]*(change ?log|what changed|(?:release|update|revision|version|change) (?:notes|history)|legacy|updates)\b'


def inherited_path(parent, path):
    """Parent documents keep their path, except the README every branch owns."""
    if path != 'README.md':
        return path
    return 'docs/upstream/README.md' if parent == 'upstream' else f'docs/branches/{parent.replace("/", "-")}.md'


def frozen_code(root, manifest, files):
    """Documentation commits leave every other file at the frozen commit."""
    ref = manifest['frozen_source']
    merged = subprocess.run(['git', '-C', str(root), 'merge-base', '--is-ancestor', ref, 'HEAD'], stderr=subprocess.DEVNULL)
    require(merged.returncode == 0, 'The frozen commit is not merged into HEAD: ' + ref)
    code = {path: entry for path, entry in tree(root, ref).items() if not document(path) and path != MANIFEST}
    for path in sorted(set(code) | {path for path in files if not document(path) and path != MANIFEST}):
        require(stamp(root / path) == code.get(path), 'Code differs from the frozen commit: ' + path)
    return len(code)


def inventory(root, manifest, branch, refs, files):
    """The documents are the owned ones and an exact copy of every parent's documents."""
    inherited = {}
    for parent in PARENTS[branch]:
        for path, entry in tree(root, refs[parent]).items():
            if document(path):
                target = inherited_path(parent, path)
                require(inherited.setdefault(target, entry) == entry, 'Parents disagree about ' + target)
    owned = set(manifest['owned_documents'])
    require(not owned & set(inherited), f'Owned document replaces a parent copy: {sorted(owned & set(inherited))}')
    actual = {path for path in files if document(path)}
    require(actual == owned | set(inherited), f'Document inventory differs: {sorted(actual ^ (owned | set(inherited)))}')
    for path, entry in inherited.items():
        require(stamp(root / path) == entry, 'Inherited document changed: ' + path)
    mirror = manifest['readme_mirror']
    require(mirror in owned and stamp(root / mirror) == stamp(root / 'README.md'), 'README and its mirror differ')
    require(stamp(root / PRINCIPLES) == tree(root, PRINCIPLES_SOURCE)[PRINCIPLES], 'Governing principles changed')
    return sorted(owned - {PRINCIPLES})


def unfenced(text):
    return re.sub(r'^```.*?^```', '', text, flags=re.M | re.S)


def structure(path, text):
    prose = unfenced(text)
    require(text.endswith('\n') and '\r' not in text and '\t' not in text, 'Line format: ' + path)
    require(not re.search(r' $', text, re.M), 'Trailing space: ' + path)
    require(len(re.findall(r'^```', text, re.M)) % 2 == 0, 'Unclosed code block: ' + path)
    require(text.startswith('# ') and len(re.findall(r'^# ', prose, re.M)) == 1, 'Title: ' + path)
    require(re.findall(r'^## (.+)$', prose, re.M) == HEADINGS, 'Sections: ' + path)
    require(all(part.strip() for part in re.split(r'^## .+$', text, flags=re.M)), 'Empty section: ' + path)
    found = re.search(DATE, text) or re.search(HISTORY, text)
    require(not found, f'Dated or historical text in {path}: {found and found[0].strip()}')


def anchors(text):
    """Heading anchors as GitHub generates them."""
    found = set()
    for heading in re.findall(r'^#{1,6} +(.+)$', unfenced(text), re.M):
        slug, number = re.sub(r'[^\w\- ]', '', heading.lower()).replace(' ', '-'), 0
        while slug + (f'-{number}' if number else '') in found:
            number += 1
        found.add(slug + (f'-{number}' if number else ''))
    return found


def targets(path, text):
    """Inline, reference, automatic and HTML link destinations."""
    labels = {label.lower(): target for label, target in re.findall(r'^ {0,3}\[([^\]]+)\]: *<?([^\s>]+)', text, re.M)}
    for name, label in re.findall(r'\[([^\]]+)\]\[([^\]]*)\]', text):
        require((label or name).lower() in labels, f'Undefined reference in {path}: {label or name}')
    return [*labels.values(), *re.findall(r'\]\( *<?([^\s)>]+)', text),
            *re.findall(r'<([a-z][a-z0-9+.-]*:[^\s>]+)>', text), *re.findall(r'(?:href|src) *= *["\']?([^"\'\s>]+)', text)]


def references(root, path, text, branch, refs):
    """Links, repository paths and commits named by a document exist."""
    prose = unfenced(text)
    pins = json.loads((root / 'Build/upstream.json').read_bytes())['sources'].values()
    code = ' '.join(re.findall(r'^```.*?^```', text, re.M | re.S) + re.findall(r'`[^`\n]*`', prose))
    for name in re.findall(r'(?<![\w./-])(?:Build|Tests|Socks5|Patches|docs|\.github)/[\w./-]*\w', code):
        require((root / name).exists(), f'Missing path in {path}: {name}')
    for sha in re.findall(r'\b(?=[0-9a-f]*[0-9])(?=[0-9a-f]*[a-f])[0-9a-f]{7,40}\b', prose):
        known = subprocess.run(['git', '-C', str(root), 'cat-file', '-e', sha], stderr=subprocess.DEVNULL)
        require(known.returncode == 0 or any(pin.startswith(sha) for pin in pins), f'Unknown commit in {path}: {sha}')
    for target in targets(path, re.sub(r'`[^`\n]*`', '', prose)):
        parts = urlsplit(unquote(target))
        if target.startswith(REPOSITORY):
            linked = target[len(REPOSITORY):].removeprefix('/blob/')
            owner = next((name for name in refs if linked.startswith(name + '/')), None)
            require(owner is not None, f'Link outside this branch and its parents in {path}: {target}')
            name = urlsplit(linked[len(owner) + 1:]).path
        elif parts.scheme:
            require(parts.scheme in ('https', 'http') and parts.netloc, f'Invalid link in {path}: {target}')
            continue
        else:
            owner = branch
            name = posixpath.normpath(posixpath.join(posixpath.dirname(path), parts.path)) if parts.path else path
            require(not parts.path.startswith('/') and name.split('/')[0] != '..', f'Link leaves the repository in {path}: {target}')
        if owner == branch:
            require((root / name).exists(), f'Broken link in {path}: {target}')
            content = (root / name).read_bytes() if (root / name).is_file() else b''
        else:
            entry = tree(root, refs[owner]).get(name)
            require(entry, f'Broken link in {path}: {target}')
            content = git(root, 'cat-file', 'blob', entry[1])
        require(not parts.fragment or parts.fragment in anchors(content.decode(errors='replace')),
                f'Missing section in {path}: {target}')


def check(root):
    manifest = json.loads((root / MANIFEST).read_bytes())
    branch, refs = lineage(root)
    listed = git(root, 'ls-files', '--cached', '--others', '--exclude-standard', '-z').decode().split('\0')
    files = {path for path in listed if path and stamp(root / path)}
    code = frozen_code(root, manifest, files)
    owned = inventory(root, manifest, branch, refs, files)
    for path in owned:
        text = (root / path).read_bytes().decode()
        structure(path, text)
        references(root, path, text, branch, refs)
    print(f'PASS: {branch}: {len(owned)} own documents, exact parent documents, {code} files at the frozen commit')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--root', type=Path, default=ROOT)
    check(parser.parse_args().root.resolve())
