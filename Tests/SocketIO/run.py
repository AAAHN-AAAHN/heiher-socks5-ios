#!/usr/bin/env python3
"""Compile the metering tests against a built engine and run them.

The C tests include the engine source that they examine and replace only the calls named in their
first comment. The network tests use the unchanged server and real sockets.
"""
import argparse
import os
from pathlib import Path
import re
import subprocess
import sys

from loopback import prepared_loopback

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
from udp_client import free_port
FOLDERS = ('src', 'src/misc', 'src/core/src', 'src/core/include', 'third-part/yaml/include',
           'third-part/hev-task-system/include', 'third-part/hev-task-system/src')
LIBRARIES = ('bin/libhev-socks5-server.a', 'third-part/yaml/bin/libyaml.a',
             'third-part/hev-task-system/bin/libhev-task-system.a')
VARIANTS = {
    'optimized': ['-O3', '-fstrict-aliasing'],
    'address': ['-O1', '-g', '-fsanitize=address,undefined', '-fno-sanitize-recover=all'],
    # GCC cannot follow the fences of the counters, which use only atomic values.
    'thread': ['-O1', '-g', '-fsanitize=thread', '-Wno-error'],
}


def run(*command, limit=120):
    print('+', *command, flush=True)
    subprocess.run(list(map(str, command)), check=True, timeout=limit,
                   env=dict(os.environ, TSAN_OPTIONS='halt_on_error=1'))


def main(core, mode, out):
    out.mkdir(parents=True, exist_ok=True)
    symbols = subprocess.check_output(['nm', '-u', core / LIBRARIES[2]], text=True)
    assert bool(re.search(r'\b_?splice$', symbols, re.M)) == (mode == 'splice'), 'Not a build for ' + mode

    def compiled(name, *flags):
        program = out / name
        run('cc', '-std=gnu11', '-Wall', '-Werror', '-pthread', *flags, *(f'-I{core / folder}' for folder in FOLDERS),
            HERE / (name + '.c'), *(core / library for library in LIBRARIES), '-o', program)
        return program

    def test(name, *flags, variants=('optimized', 'address'), arguments=((),)):
        for variant in variants:
            program = compiled(name, *VARIANTS[variant], *flags)
            for values in arguments:
                run(program, *values)

    run(sys.executable, HERE / 'loopback_check.py')
    test('counters', variants=('address', 'thread'))
    test('counters', variants=('optimized',), arguments=((), ('cost',)))
    test('socket_observer')
    test('socket_observer', '-DFORCE_FALLBACK')
    test('stream_matrix', *(['-DENABLE_IO_SPLICE_SYSCALL'] if mode == 'splice' else []))
    test('connected_peer')
    test('socket_writer', variants=('optimized', 'address', 'thread'))
    test('session_lifecycle')

    host = compiled('meter_host', '-O2', HERE / 'ready_worker.c')
    with prepared_loopback():
        if sys.platform == 'linux':
            clients = [(workers, family, free_port()) for workers in (1, 4, 8) for family in (4, 6)]
            test('accept_reset', variants=('optimized',), arguments=clients)
        else:
            print('NOT RUN: a client that resets its connection before the session starts needs Linux', flush=True)
        run(sys.executable, HERE / 'integration.py', '--host', host, '--out', out / 'network', limit=300)
        run(sys.executable, HERE / 'restart.py', '--host', host, '--out', out / 'restart')
    print(f'PASS: socket metering, {mode} transfers')


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--core', type=Path, required=True)
    parser.add_argument('--mode', choices=['buffered', 'splice'], required=True)
    parser.add_argument('--out', type=Path, required=True)
    options = parser.parse_args()
    main(options.core.resolve(), options.mode, options.out.resolve())
