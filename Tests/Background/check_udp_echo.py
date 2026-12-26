#!/usr/bin/env python3
"""UDP Echo: input, storage, model, SOCKS5 client, schedule, the app's server and its listener.

check_udp_echo.py --core ENGINE --out DIR [NAME...]
ENGINE is the patched and built engine. A NAME limits the run to the tests whose names contain it.
"""
import argparse
import concurrent.futures
import os
import pathlib
import shutil
import subprocess
import sys
import time
import traceback

import UDPEchoNativeTests
import UDPEchoSchedulerTests
import UDPEchoTransportTests
from udp_echo_peer import Peer, silent
from udp_echo_receiver import Receiver

HERE = pathlib.Path(__file__).resolve().parent
PRODUCT = HERE.parents[1] / 'Socks5/BackgroundKeepAlive'
LINUX = sys.platform == 'linux'


def command(*parts, **options):
    result = subprocess.run([str(part) for part in parts], stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                            text=True, **options)
    if result.returncode:
        raise SystemExit(f'{" ".join(str(part) for part in parts)}\nended with {result.returncode}\n{result.stdout}')
    return result.stdout


def receiver_contract():
    """A ready receiver that later dies cannot make a fixture pass."""
    def child(code, wait=False):
        receiver = Receiver.__new__(Receiver)
        body = 'import json, sys; print(json.dumps(dict(ready=True)), flush=True); '
        receiver.start([sys.executable, '-c', body + ('sys.stdin.read(); ' if wait else '') + f'sys.exit({code})'])
        if not wait:
            assert receiver.process.wait(5) == code
        return receiver

    with child(0, wait=True):
        pass
    for primary in (None, SystemExit(0), ValueError('primary failure')):
        try:
            with child(7):
                if primary is not None:
                    raise primary
        except RuntimeError as error:
            assert (primary is None or isinstance(primary, SystemExit)) and 'ended with 7' in str(error)
        except ValueError as error:
            assert error is primary and any('ended with 7' in note for note in error.__notes__)
        else:
            raise AssertionError('An abnormal receiver exit was accepted')


class Build:
    """The test programs, all from the production sources."""

    def __init__(self, core, out):
        self.core, self.out = core, out
        self.probe, self.server, self.listener, self.bridge = (out / name for name in (
            'probe', 'server', 'listener-info', 'listener-bridge'))
        self.services = {out / f'service-swift{version}{level}': (version, level)
                         for version, level in (('5', '-Onone'), ('5', '-O'), ('6', '-Onone'))}
        self.faults = out / 'faults.so'
        self.checked = {**os.environ, 'LD_PRELOAD': str(self.faults)} if LINUX else None

    def make(self):
        core, libraries = self.core, [self.core / path for path in (
            'bin/libhev-socks5-server.a', 'third-part/hev-task-system/bin/libhev-task-system.a',
            'third-part/yaml/bin/libyaml.a')]
        client, store, service, model, endpoint = (PRODUCT / name for name in (
            'Socks5UDPClient.swift', 'PeriodicUDPEchoStore.swift', 'PeriodicUDPEchoService.swift',
            'PeriodicUDPEchoModel.swift', 'Socks5ServerEndpoint.swift'))
        sockets = HERE / 'UDPEchoSockets.swift'
        module = self.out / 'module'
        module.mkdir(exist_ok=True)
        shutil.copy(core / 'src/hev-main.h', module)
        shutil.copy(core / 'module.modulemap', module)
        wrap = ['-Wl,--wrap=hev_task_run', '-Wl,--wrap=pthread_mutex_lock'] if LINUX else []
        c = ['cc', '-O2', '-Wall', '-Wextra', '-Werror', '-pthread', '-I', core / 'src']
        swift = ['swiftc', '-strict-concurrency=complete', '-warnings-as-errors',
                 '-module-cache-path', self.out / 'module-cache']
        commands = [
            [*c, HERE / 'UDPEchoNativeServer.c', *libraries, '-o', self.server],
            [*c, *wrap, HERE / 'listener_info.c', *libraries, '-o', self.listener],
            [*swift, '-swift-version', '6', '-I', module, client, endpoint, HERE / 'ListenerEndpointBridge.swift',
             *libraries, '-o', self.bridge],
            [*swift, '-swift-version', '6', '-O', client, store, service, sockets, HERE / 'UDPEchoProbe.swift',
             '-o', self.probe]]
        commands += [[*swift, '-swift-version', version, level, client, store, service, model, sockets,
                      HERE / 'UDPEchoObservableMocks.swift', HERE / 'UDPEchoServiceTests.swift', '-o', path]
                     for path, (version, level) in self.services.items()]
        if LINUX:
            commands.append(['cc', '-Wall', '-Wextra', '-Werror', '-fPIC', '-shared',
                             HERE / 'UDPEchoTransportIO.c', '-ldl', '-o', self.faults])
        with concurrent.futures.ThreadPoolExecutor(2) as pool:
            list(pool.map(lambda parts: command(*parts), commands))

    def programs(self):
        """Tests that are complete programs."""
        def service(path):
            with Peer(replies=silent) as peer:
                command(path, peer.port, timeout=60)

        return {**{path.name: lambda path=path: service(path) for path in self.services},
                'listener information': lambda: command(self.listener, timeout=90),
                'listener address in Swift': lambda: command(self.bridge, timeout=60),
                'receiver process cleanup': receiver_contract}


def run(tests, workers, repeats=True):
    """Runs the tests and returns the names of those that failed. Late ones get a second attempt, each alone."""
    late = {}

    def attempt(name):
        start = time.monotonic()
        try:
            tests[name]()
        except (Exception, SystemExit) as reason:
            again = repeats and isinstance(reason, UDPEchoSchedulerTests.Late)
            print(f'{"LATE" if again else "FAIL"} {name}\n{traceback.format_exc()}', flush=True)
            if not again:
                return name
            late[name] = tests[name]
        else:
            print(f'PASS {name} ({time.monotonic() - start:.1f} s)', flush=True)

    with concurrent.futures.ThreadPoolExecutor(workers) as pool:
        failed = [name for name in pool.map(attempt, tests) if name]
    return failed + (run(late, 1, repeats=False) if late else [])


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--core', type=pathlib.Path, required=True)
    parser.add_argument('--out', type=pathlib.Path, required=True)
    parser.add_argument('names', nargs='*')
    options = parser.parse_args()
    if not __debug__:
        raise SystemExit('The tests need assertions, so run Python without -O.')
    options.out.mkdir(parents=True, exist_ok=True)
    build = Build(options.core.resolve(), options.out.resolve())
    build.make()
    modules = UDPEchoNativeTests, UDPEchoSchedulerTests, UDPEchoTransportTests      # The longest tests first.
    # Most tests wait for their schedule, so several share a processor. The others need it for themselves.
    programs, waiting, loading = build.programs(), {}, {}
    for module in modules:
        waiting.update(module.tests(build))
        loading.update(getattr(module, 'loads', lambda _: {})(build))
    if not LINUX:
        print('NOT RUN: faults in socket calls, name lookups that wait, and long destination lists need Linux')
    if options.names:
        programs, waiting, loading = (
            {name: test for name, test in tests.items() if any(part in name for part in options.names)}
            for tests in (programs, waiting, loading))
        if not (programs or waiting or loading):
            raise SystemExit('No UDP Echo test has such a name.')
    # Linux has a whole network of loopback addresses for long destination lists.
    with Receiver('0.0.0.0' if LINUX else '127.0.0.1', '::1') as build.receiver:
        failed = run(programs, os.cpu_count()) + run(waiting, min(12, 4 * os.cpu_count())) + run(loading, 1)
        assert build.receiver.ask()['valid'], 'A datagram other than one zero byte arrived.'
    count = len(programs) + len(waiting) + len(loading)
    if failed:
        raise SystemExit(f'{len(failed)} of {count} UDP Echo tests failed: ' + ', '.join(failed))
    print(f'PASS: {count} UDP Echo tests')


if __name__ == '__main__':
    main()
