#!/usr/bin/env python3
"""Run one declared UI test file against the app and the built framework on a new iOS 27 Simulator.

The test target exists only in a temporary copy of the project. Simulator results say nothing about
a signed installation, SideStore, LiveContainer or background execution on a device.
"""
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import time

from repository import FEATURES, ROOT, execute

CONFIG = json.loads((ROOT / FEATURES).read_bytes())
PRODUCT = ROOT / '.build' / CONFIG['name']
SCHEME = '''<?xml version="1.0" encoding="UTF-8"?>
<Scheme version="1.7"><BuildAction buildImplicitDependencies="YES"><BuildActionEntries>
<BuildActionEntry buildForTesting="YES" buildForRunning="YES">{app}</BuildActionEntry>
<BuildActionEntry buildForTesting="YES">{tests}</BuildActionEntry></BuildActionEntries></BuildAction>
<TestAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB"
selectedLauncherIdentifier="Xcode.IDEFoundation.Launcher.LLDB"><MacroExpansion>{app}</MacroExpansion>
<Testables><TestableReference skipped="NO">{tests}</TestableReference></Testables></TestAction></Scheme>
'''
REFERENCE = ('<BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{}" BuildableName="{}" '
             'BlueprintName="{}" ReferencedContainer="container:Socks5.xcodeproj"/>')


def run(log, limit, *command, env=None):
    """Keep the complete output; a failure or timeout shows its end."""
    result = execute(list(map(str, command)), log, limit, env=os.environ | (env or {}))
    print(f'{log.stem}: {result or "ok"}', flush=True)
    if result:
        print('\n'.join(log.read_text(errors='replace').splitlines()[-200:]), flush=True)
        raise SystemExit(f'FAIL: {log.stem}: {result}')


def output(*command, limit=60):
    return subprocess.run(list(map(str, command)), check=True, stdout=subprocess.PIPE, text=True, timeout=limit).stdout.strip()


def project(folder, tests, bundle):
    """Copy the committed app, link the patched framework and add the test file with its support as a UI test target."""
    archive = subprocess.run(['git', '-C', str(ROOT), 'archive', 'HEAD'], check=True, stdout=subprocess.PIPE).stdout
    subprocess.run(['tar', '-x', '-C', str(folder)], input=archive, check=True)
    shutil.rmtree(folder / 'HevSocks5Server.xcframework')
    shutil.copytree(PRODUCT / 'HevSocks5Server.xcframework', folder / 'HevSocks5Server.xcframework')
    shutil.copy(ROOT / tests, folder / 'UITests.swift')
    shutil.copy(ROOT / 'Build/UITestSupport.swift', folder)
    path = folder / 'Socks5.xcodeproj/project.pbxproj'
    value = json.loads(output('plutil', '-convert', 'json', '-o', '-', path))
    objects = value['objects']
    root = objects[value['rootObject']]
    app = root['targets'][0]
    for configuration in objects[objects[app]['buildConfigurationList']]['buildConfigurations']:
        objects[configuration]['buildSettings']['PRODUCT_BUNDLE_IDENTIFIER'] = bundle

    def add(isa, **fields):
        key = hashlib.sha256((isa + json.dumps(fields)).encode()).hexdigest()[:24].upper()
        objects[key] = {'isa': isa, **fields}
        return key

    sources = [add('PBXFileReference', lastKnownFileType='sourcecode.swift', path=name, sourceTree='<group>')
               for name in ('UITests.swift', 'UITestSupport.swift')]
    product = add('PBXFileReference', explicitFileType='wrapper.cfbundle', path='UITests.xctest', sourceTree='BUILT_PRODUCTS_DIR')
    phase = add('PBXSourcesBuildPhase', buildActionMask='2147483647', runOnlyForDeploymentPostprocessing='0',
                files=[add('PBXBuildFile', fileRef=source) for source in sources])
    settings = {'PRODUCT_BUNDLE_IDENTIFIER': bundle + '.UITests', 'PRODUCT_NAME': 'UITests', 'TEST_TARGET_NAME': 'Socks5',
                'GENERATE_INFOPLIST_FILE': 'YES', 'SWIFT_VERSION': '5.0', 'TARGETED_DEVICE_FAMILY': '1,2',
                'LD_RUNPATH_SEARCH_PATHS': ['$(inherited)', '@executable_path/Frameworks', '@loader_path/Frameworks']}
    debug = add('XCBuildConfiguration', name='Debug', buildSettings=settings)
    configurations = add('XCConfigurationList', buildConfigurations=[debug], defaultConfigurationName='Debug')
    proxy = add('PBXContainerItemProxy', containerPortal=value['rootObject'], proxyType='1',
                remoteGlobalIDString=app, remoteInfo='Socks5')
    target = add('PBXNativeTarget', name='UITests', productName='UITests', productReference=product,
                 productType='com.apple.product-type.bundle.ui-testing', buildConfigurationList=configurations,
                 buildPhases=[phase], buildRules=[], dependencies=[add('PBXTargetDependency', target=app, targetProxy=proxy)])
    root['targets'].append(target)
    objects[root['mainGroup']]['children'] += sources
    objects[root['productRefGroup']]['children'].append(product)
    path.write_bytes(plistlib.dumps(value))
    scheme = folder / 'Socks5.xcodeproj/xcshareddata/xcschemes/UITests.xcscheme'
    scheme.parent.mkdir(parents=True, exist_ok=True)
    scheme.write_text(SCHEME.format(app=REFERENCE.format(app, 'Socks5.app', 'Socks5'),
                                    tests=REFERENCE.format(target, 'UITests.xctest', 'UITests')))


@contextmanager
def simulator(model):
    """A new device; it boots while the app is compiled."""
    runtimes = json.loads(output('xcrun', 'simctl', 'list', 'runtimes', '--json'))['runtimes']
    # An image can also contain runtimes that only a single new device supports.
    runtime, kind = [(item, kind) for item in runtimes if item['isAvailable'] and item['name'].startswith('iOS 27')
                     for kind in item['supportedDeviceTypes'] if kind['name'] == model][-1]
    device = output('xcrun', 'simctl', 'create', 'Socks5 UI tests', kind['identifier'], runtime['identifier'])
    try:
        print(f'{kind["name"]}, {runtime["name"]} ({runtime["buildversion"]}), {output("xcodebuild", "-version")}', flush=True)
        output('xcrun', 'simctl', 'boot', device, limit=120)
        yield device
    finally:
        primary = sys.exc_info()[0] is not None
        errors = []
        for action in ('shutdown', 'delete'):
            try:
                subprocess.run(['xcrun', 'simctl', action, device], timeout=30, check=True)
            except (subprocess.SubprocessError, OSError) as error:
                errors.append(f'{action}: {error}')
        if errors:
            message = 'Simulator cleanup: ' + '; '.join(errors)
            print(message, flush=True)
            if not primary:
                raise SystemExit('FAIL: ' + message)


def readiness_line(stream, limit=30):
    """Read a complete readiness line, including newline, within one deadline."""
    end = time.monotonic() + limit
    data = bytearray()
    while True:
        remaining = end - time.monotonic()
        if remaining <= 0 or not select.select([stream], [], [], remaining)[0]:
            return b''
        part = os.read(stream.fileno(), 4096)
        if not part:
            return b''
        data.extend(part)
        if b'\n' in data:
            return bytes(data.split(b'\n', 1)[0])


@contextmanager
def fixture(command, out):
    """A host process that prints its test environment as one JSON line and runs until SIGTERM."""
    if not command:
        yield {}
        return
    with (out / 'fixture.log').open('wb') as log:
        process = subprocess.Popen(command, cwd=ROOT, stdout=subprocess.PIPE, stderr=log, start_new_session=True)
        try:
            line = readiness_line(process.stdout)
            if not line:
                raise SystemExit('FAIL: the fixture is not ready: ' + (out / 'fixture.log').read_text())
            yield {'TEST_RUNNER_' + key: str(value) for key, value in json.loads(line)['env'].items()}
        finally:
            primary = sys.exc_info()[0] is not None
            errors = []
            try:
                if process.poll() is None:
                    process.terminate()
                try:
                    status = process.wait(10)
                except subprocess.TimeoutExpired:
                    process.kill()
                    status = process.wait(10)
                if status not in (0, -signal.SIGTERM):
                    errors.append(f'fixture ended with {status}: ' + (out / 'fixture.log').read_text())
            except (OSError, subprocess.SubprocessError) as error:
                errors.append(str(error))
            finally:
                # A fixture that exits may leave its descendants running.
                # Match the fail-closed command cleanup contract in repository.execute.
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                except OSError as error:
                    errors.append(f'fixture process group: {error}')
                else:
                    errors.append('fixture processes outlive the command')
                process.stdout.close()
            if errors:
                message = '; '.join(errors)
                print(f'Fixture cleanup: {message}', flush=True)
                if not primary:
                    raise SystemExit(f'FAIL: {message}')


def results(out, count):
    """Every test method ran and passed; screenshots get their readable names."""
    bundle = out / 'UI.xcresult'
    raw = output('xcrun', 'xcresulttool', 'get', 'test-results', 'summary', '--path', bundle, limit=180)
    (out / 'test-summary.json').write_text(raw + '\n')
    summary = json.loads(raw)
    for failure in summary.get('testFailures', []):
        print('FAILED', failure.get('testName'), failure.get('failureText'), flush=True)
    folder = out / 'attachments'
    output('xcrun', 'xcresulttool', 'export', 'attachments', '--path', bundle, '--output-path', folder, limit=180)
    renamed = {}
    for test in json.loads((folder / 'manifest.json').read_text()):
        for item in test['attachments']:
            # A failure adds the names of the elements it looked for, and these contain quotation marks.
            name = re.sub(r'[^\w. -]', '_', item['suggestedHumanReadableName'])
            original = item['exportedFileName']
            candidate = name if name not in ('', '.', '..') else 'attachment'
            serial = 1
            while (folder / candidate).exists() and candidate != original:
                serial += 1
                candidate = f'{serial}-{name}'
            if candidate != original:
                (folder / original).rename(folder / candidate)
            renamed[original] = candidate
    (out / 'attachment-names.json').write_text(json.dumps(renamed, indent=2) + '\n')
    found = [summary[key] for key in ('passedTests', 'failedTests', 'skippedTests')]
    print('passed, failed, skipped:', found, flush=True)
    return found == [count, 0, 0]


def main(name):
    entry = next(item for item in CONFIG['ui'] if item['name'] == name)
    bundle = entry.get('bundle_id', 'hev.Socks5')
    count = len(re.findall(r'^\s*(?:@MainActor )?func test\w+\(', (ROOT / entry['tests']).read_text(), re.M))
    if not count:
        raise SystemExit('FAIL: no test method in ' + entry['tests'])
    head = output('git', '-C', ROOT, 'rev-parse', 'HEAD')
    if not (PRODUCT / 'commit').exists() or (PRODUCT / 'commit').read_text().strip() != head:
        raise SystemExit('FAIL: the product stage has not passed for ' + head)
    out = ROOT / 'artifacts' / CONFIG['name'] / ('ui-' + name)
    shutil.rmtree(out, ignore_errors=True)
    out.mkdir(parents=True)
    with tempfile.TemporaryDirectory(prefix='ui-', dir=ROOT / '.build') as directory, simulator(entry.get('device', 'iPhone 16')) as device:
        folder = Path(directory)
        project(folder, entry['tests'], bundle)
        build = ['-project', folder / 'Socks5.xcodeproj', '-scheme', 'UITests', '-derivedDataPath', folder / 'DerivedData',
                 '-destination', 'id=' + device, 'CODE_SIGNING_ALLOWED=NO', 'SWIFT_TREAT_WARNINGS_AS_ERRORS=YES',
                 'MARKETING_VERSION=3.0.0', 'CURRENT_PROJECT_VERSION=1']
        run(out / 'ui-build.log', 900, 'xcodebuild', 'build-for-testing', *build)
        run(out / 'ui-boot.log', 120, 'xcrun', 'simctl', 'bootstatus', device, '-b')
        with fixture(entry.get('fixture'), out) as env:
            try:
                run(out / 'ui-test.log', 900, 'xcodebuild', 'test-without-building', *build, '-resultBundlePath',
                    out / 'UI.xcresult', '-collect-test-diagnostics', 'never', env=env)
            except BaseException:
                if (out / 'UI.xcresult').exists():
                    try:
                        results(out, count)
                    except Exception as error:
                        print(f'Result extraction after test failure: {error}', flush=True)
                raise
            else:
                passed = (out / 'UI.xcresult').exists() and results(out, count)
        if not passed:
            raise SystemExit(f'FAIL: {name}: expected {count} passed tests')
        if entry.get('verify'):
            container = None
            if any('{container}' in part for part in entry['verify']):
                container = output('xcrun', 'simctl', 'get_app_container', device, bundle, 'data')
            run(out / 'ui-verify.log', 60, *[part.format(container=container, out=out) for part in entry['verify']])
    print(f'PASS: {name}: {count} tests')


if __name__ == '__main__':
    signal.signal(signal.SIGTERM, lambda *_: sys.exit('FAIL: stopped'))
    if sys.argv[1:] == ['--list']:
        print(json.dumps([item['name'] for item in CONFIG['ui']]))
    else:
        main(*sys.argv[1:])
