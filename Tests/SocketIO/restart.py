#!/usr/bin/env python3
"""Restart the real server: the values and the order of the addresses begin again with each run.

The order is that of the first byte. It is reversed in every second run, and one client connects
before all others but sends its first byte last.
"""
import argparse
from pathlib import Path

from integration import Host, same

CLIENTS = ('127.0.0.2', '127.0.0.3', '127.0.0.4', '::1')


def main(binary, out, cycles):
    host = Host(binary, out)
    try:
        # The first connection fills the class tables of the engine without a lock, so it must be alone.
        host.control(CLIENTS[0]).close()
        same(host.command('restart'), ['READY'], 'restart after the first connection')
        host.reset()
        generation = int(host.command('generation')[1])
        for cycle in range(cycles):
            same(host.snapshot(), ({}, [0, 0]), f'cycle {cycle} before the first byte')
            order = CLIENTS[::-1] if cycle % 2 else CLIENTS
            with host.open(order[-1]) as last:
                for source in order[:-1]:
                    host.control(source).close()
                host.negotiate(last, order[-1])
                host.check(f'cycle {cycle}')
                same(tuple(host.snapshot()[0]), order, f'order in cycle {cycle}')
            same(host.command('restart'), ['READY'], f'restart after cycle {cycle}')
            host.reset()
            same(host.command('generation'), ['GENERATION', str(generation + cycle + 1)], 'number of the run')
    finally:
        host.close()
    print(f'PASS restart: {cycles} runs with 4 workers')


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--host', type=Path, required=True)
    parser.add_argument('--out', type=Path, required=True)
    parser.add_argument('--cycles', type=int, default=200)
    options = parser.parse_args()
    if options.cycles < 1:
        parser.error('--cycles must be positive')
    main(options.host.resolve(), options.out, options.cycles)
