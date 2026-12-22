#!/usr/bin/env python3
"""Compile the Statistics sources of the app on the host and run their tests.

The model and the sampler run against scripted counters, the writer against the built engine.
"""
import argparse
from pathlib import Path
import shutil
import subprocess

HERE = Path(__file__).resolve().parent
SOURCES = HERE.parents[1] / 'Socks5/Statistics'
LIBRARIES = ('bin/libhev-socks5-server.a', 'third-part/yaml/bin/libyaml.a',
             'third-part/hev-task-system/bin/libhev-task-system.a')
TESTS = (
    (HERE.parent / 'traffic_statistics_model.swift', 'TrafficStatistics.swift'),
    (HERE / 'client_model.swift', 'TrafficStatistics.swift'),
    (HERE / 'sampler.swift', 'TrafficStatistics.swift', 'TrafficStatisticsSampler.swift'),
    (HERE / 'writer.swift', 'TrafficStatistics.swift', 'TrafficStatisticsSampler.swift', 'SocketIOWriter.swift'),
)


def run(*command, limit=300):
    print('+', *command, flush=True)
    subprocess.run(list(map(str, command)), check=True, timeout=limit)


def main(core, out):
    module = out / 'module'
    module.mkdir(parents=True, exist_ok=True)
    for path in ('module.modulemap', 'src/hev-main.h'):
        shutil.copy(core / path, module)
    for test, *sources in TESTS:
        libraries = [core / library for library in LIBRARIES] if test.stem == 'writer' else []
        for optimization in ('-Onone', '-O'):
            program = out / (test.stem + optimization)
            run('swiftc', '-swift-version', 5, '-strict-concurrency=complete', '-warnings-as-errors', optimization,
                '-I', module, *(SOURCES / source for source in sources), test, *libraries, '-o', program)
            run(program, limit=60)
    print('PASS: statistics model, sampling and writer')


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--core', type=Path, required=True)
    parser.add_argument('--out', type=Path, required=True)
    options = parser.parse_args()
    main(options.core.resolve(), options.out.resolve())
