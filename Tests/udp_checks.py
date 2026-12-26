#!/usr/bin/env python3
"""All UDP checks of a built engine: C tests of the patched functions, then real traffic.

usage: udp_checks.py --core CORE --mode buffered|splice --out DIR
CORE holds the patched sources, their static libraries and the server, built in the given mode.
"""
import argparse
import concurrent.futures
from pathlib import Path
import subprocess
import sys
import time
import traceback

import udp_benchmark
import udp_lifetime
import udp_network

FOLDER = Path(__file__).resolve().parent
BUILDS = {
    'sanitized': ['-O1', '-g', '-fno-omit-frame-pointer', '-fsanitize=address,undefined', '-fno-sanitize-recover=all'],
    'optimized': ['-O3', '-fstrict-aliasing'],
}
PLATFORMS = {'': [], 'darwin': ['-DPLATFORM_PATHS=1'], 'other': ['-DPLATFORM_PATHS=2'],
             'plain': ['-DNO_UDP_SEGMENT']}
SOURCES = ['udp_address_conversion', 'udp_buffer_io', 'udp_buffer_live', 'udp_buffer_send', 'udp_buffer_unit',
           'udp_netaddr_errors', 'udp_relay_port', 'udp_sockaddr_unit', 'udp_splicer_lifetime',
           'udp_stream_boundaries']
SLOW = 'udp_buffer_live'  # Waits most of its time and runs beside the other tests.


def compile_test(core, out, source, build, platform=''):
    program = out / '-'.join(filter(None, [source, platform, build]))
    include = ('src', 'src/misc', 'src/core/src', 'src/core/include', 'third-part/hev-task-system/include',
               'third-part/hev-task-system/src')
    library = ('bin/libhev-socks5-server.a', 'third-part/yaml/bin/libyaml.a',
               'third-part/hev-task-system/bin/libhev-task-system.a')
    command = ['cc', '-std=gnu11', '-Wall', '-Werror', '-pthread', *BUILDS[build], *PLATFORMS[platform],
               *(f'-I{core / path}' for path in include), FOLDER / (source + '.c'),
               *(core / path for path in library), '-o', program]
    result = subprocess.run(command, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    assert result.returncode == 0, f'{source} does not compile:\n{result.stdout}'
    return program


def execute(program):
    result = subprocess.run([program], text=True, timeout=300, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    assert result.returncode == 0, f'exit code {result.returncode}\n{result.stdout}'
    print(result.stdout, end='')


def c_tests(core, out):
    """Name and action of every C test."""
    jobs = [(source, build) for source in SOURCES for build in BUILDS] + [('udp_buffer_cost', 'optimized')]
    if sys.platform == 'linux':
        jobs += [('udp_gso', build) for build in BUILDS]
        # The code for other systems also runs here.
        jobs += [(source, build, platform) for build in BUILDS for source, platform in (
            ('udp_buffer_io', 'darwin'), ('udp_buffer_io', 'other'), ('udp_buffer_send', 'darwin'), ('udp_gso', 'plain'))]
    with concurrent.futures.ThreadPoolExecutor(3) as pool:
        programs = list(pool.map(lambda job: compile_test(core, out, *job), jobs))
    pool = concurrent.futures.ThreadPoolExecutor(len(BUILDS))
    waiting = [(program.name, pool.submit(execute, program).result) for program in programs if SLOW in program.name]
    for program in programs:
        if SLOW not in program.name:
            yield program.name, lambda program=program: execute(program)
    yield from waiting


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--core', type=Path, required=True)
    parser.add_argument('--mode', choices=('buffered', 'splice'), required=True)
    parser.add_argument('--out', type=Path, required=True)
    options = parser.parse_args()
    core, out = options.core.resolve(), options.out.resolve()
    out.mkdir(parents=True, exist_ok=True)
    if sys.platform != 'linux':
        print('NOT RUN: segmentation offload, and the code for other systems, need Linux')
    server = core / 'bin/hev-socks5-server'
    lifetimes = list(udp_lifetime.tests(server, out))  # Starts the test that takes a minute.
    tests = [*c_tests(core, out), *udp_network.tests(server, out), *lifetimes,
             ('benchmark', lambda: udp_benchmark.compare(core, options.mode, out))]
    failures = []
    for name, action in tests:
        started = time.monotonic()
        try:
            action()
        except Exception as error:
            place = traceback.extract_tb(error.__traceback__)[-1]
            failures.append(f'FAIL {name}: {type(error).__name__}: {error} (line {place.lineno} of {place.name})')
            print(failures[-1], flush=True)
        else:
            print(f'PASS {name} ({time.monotonic() - started:.1f} s)', flush=True)
    if failures:
        raise SystemExit('\n'.join([*failures, f'FAIL: {len(failures)} of {len(tests)} UDP tests']))
    print(f'PASS: {len(tests)} UDP tests')


if __name__ == '__main__':
    if not __debug__:
        raise SystemExit('The tests need assertions')
    main()
