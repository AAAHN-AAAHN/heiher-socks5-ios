#!/usr/bin/env python3
"""Compare the engine with the engine before the metering patches under the same load.

Both servers run at the same time and work in short turns, so that all that the machine does besides
meets both. The ratio of a load is the median of rounds with new servers, a round is the median of
its turns.
"""
import argparse
import json
import os
from pathlib import Path
import resource
import shutil
import socket
from statistics import geometric_mean, median
import subprocess
import tempfile
import time

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
# A transfer costs the engine at least one system call of about a microsecond, counting it some
# nanoseconds. One more system call for each transfer, for example to ask for the peer again, takes
# about 10 % more time and 18 % more processor time on average over these loads and must not pass.
LIMIT = 1.08
# A session is 24 bytes larger, a worker 2 KiB and an address 0.2 KiB. The limit leaves room for
# whole pages, but not for another KiB for each session.
MEMORY_LIMIT = 128
IDLE = 200
ROUNDS, TURNS = 3, 200
# What is measured, and the arguments of load.c: the kind, the operations of one turn, and for
# datagrams the number that is on the way at once and the size.
LOADS = (
    ('datagram, one by one', 'datagrams', 200, 1, 64),
    ('datagram, 32 at once', 'datagrams', 640, 32, 64),
    ('datagram of 1000 bytes', 'datagrams', 320, 8, 1000),
    ('stream block of 64 KiB', 'stream', 60),
    ('connection', 'connections', 20),
)


class Server:
    def __init__(self, core, out):
        with socket.socket() as probe:
            probe.bind(('127.0.0.1', 0))
            self.port = probe.getsockname()[1]
        config = out / f'{self.port}.yml'
        config.write_text(f"main:\n  workers: 1\n  port: {self.port}\n  listen-address: '::'\n  udp-port: 0\n")
        self.process = subprocess.Popen([core / 'bin/hev-socks5-server', config])

    def __enter__(self):
        for _ in range(500):
            with socket.socket() as client:
                if not client.connect_ex(('127.0.0.1', self.port)):
                    return self
            time.sleep(.01)
        raise RuntimeError('The server does not listen')

    def __exit__(self, *_):
        self.process.kill()
        self.process.wait()


def build_parent(core, mode, parent):
    """The engine before the metering patches and those that follow them, built with the same options."""
    shutil.copytree(core, parent, symlinks=True)
    patches = json.loads((ROOT / 'Build/features.json').read_bytes())['patches']
    first = [patch['file'] for patch in patches].index('hev-socket-meter-task.patch')
    for patch in reversed(patches[first:]):
        subprocess.run(['git', '-C', parent / patch['repository'], 'apply', '-R', ROOT / 'Patches' / patch['file']],
                       check=True)
    splice = mode == 'splice'
    for arguments in (['clean'], ['-j3', f'ENABLE_IO_SPLICE_SYSCALL={int(splice)}',
                                  'CFLAGS=' + '-DENABLE_IO_SPLICE_SYSCALL' * splice, 'exec']):
        subprocess.run(['make', '-C', parent, *arguments], check=True, stdout=subprocess.DEVNULL)


def run_load(cores, load, out, turns, *arguments):
    """The median of each column that load.c prints."""
    with Server(cores[0], out) as parent, Server(cores[1], out) as metered:
        servers = [value for server in (parent, metered) for value in (server.port, server.process.pid)]
        output = subprocess.check_output(list(map(str, (load, *servers, turns, *arguments))), text=True, timeout=120)
    return [median(map(float, column)) for column in zip(*map(str.split, output.splitlines()))]


def compare(cores, load, out):
    """The mean ratios of time and CPU time, and the additional memory in KiB."""
    ratios = []
    for name, kind, operations, *details in LOADS:
        rounds = [run_load(cores, load, out, TURNS, kind, operations, *details) for _ in range(ROUNDS)]
        ratios.append([median(row[column + 1] / row[column] for row in rounds) for column in (0, 2)])
        times = [median(column) / operations for column in zip(*rounds)]
        print('{}: {:.2f} -> {:.2f} us ({:.3f}), CPU {:.2f} -> {:.2f} us ({:.3f})'.format(
            name, *times[:2], ratios[-1][0], *times[2:], ratios[-1][1]), flush=True)
    memory = [median(column) for column in zip(*[run_load(cores, load, out, 0, 'idle', IDLE) for _ in range(ROUNDS)])]
    print('{} idle associations: {:.0f} -> {:.0f} KiB'.format(IDLE, *memory), flush=True)
    return [geometric_mean(values) for values in zip(*ratios)], memory[1] - memory[0]


def main(core, mode, out):
    load = out / 'load'
    subprocess.run(['cc', '-std=gnu11', '-O2', '-Wall', '-Werror', '-pthread', HERE / 'load.c', '-o', load], check=True)
    resource.setrlimit(resource.RLIMIT_NOFILE, (4096, resource.getrlimit(resource.RLIMIT_NOFILE)[1]))
    with tempfile.TemporaryDirectory(dir=out) as folder:
        parent = Path(folder) / 'parent'
        build_parent(core, mode, parent)
        if hasattr(os, 'sched_setaffinity'):
            # On one processor every change between a client and a server costs the same.
            os.sched_setaffinity(0, {max(os.sched_getaffinity(0))})
        (elapsed, cpu), memory = compare((parent, core), load, out)
    print(f'mean: time {elapsed:.3f}, CPU {cpu:.3f}, limit {LIMIT}; memory {memory:+.0f} KiB, limit {MEMORY_LIMIT}')
    assert elapsed < LIMIT and cpu < LIMIT and memory < MEMORY_LIMIT, 'Metering costs more than its limit'
    print(f'PASS: cost of metering, {mode} transfers')


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--core', type=Path, required=True)
    parser.add_argument('--mode', choices=['buffered', 'splice'], required=True)
    parser.add_argument('--out', type=Path, required=True)
    options = parser.parse_args()
    main(options.core.resolve(), options.mode, options.out.resolve())
