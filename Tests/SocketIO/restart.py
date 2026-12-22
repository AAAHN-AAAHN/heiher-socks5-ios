#!/usr/bin/env python3
"""Restart the real server: the values and the order of the addresses begin again with each run.

The order is that of the first byte. It is reversed in every second run, and one client connects
before all others but sends its first byte last.
"""
import argparse
from pathlib import Path

from integration import Host

CLIENTS = ('127.0.0.2', '127.0.0.3', '127.0.0.4', '::1')


def main(binary, out, cycles):
    host = Host(binary, out)
    try:
        generation = int(host.command('generation')[1])
        for cycle in range(cycles):
            assert host.snapshot() == ({}, [0, 0]), cycle
            order = CLIENTS[::-1] if cycle % 2 else CLIENTS
            with host.open(order[-1]) as last:
                for source in order[:-1]:
                    host.control(source).close()
                host.negotiate(last, order[-1])
                host.check(f'cycle {cycle}')
                shown = tuple(host.snapshot()[0])
                assert shown == order, f'cycle {cycle}: {shown}, expected {order}'
            assert host.command('restart') == ['READY']
            host.reset()
            assert host.command('generation') == ['GENERATION', str(generation + cycle + 1)]
    finally:
        host.close()
    print(f'PASS restart: {cycles} runs with 4 workers')


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--host', type=Path, required=True)
    parser.add_argument('--out', type=Path, required=True)
    parser.add_argument('--cycles', type=int, default=200)
    options = parser.parse_args()
    main(options.host.resolve(), options.out, options.cycles)
