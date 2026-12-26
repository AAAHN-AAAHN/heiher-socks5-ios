#!/usr/bin/env python3
"""Compare the statistics of the real server with the bytes at the sockets of its peers.

The expected values come only from what the clients and services of this test send and receive.
"""
import argparse
import os
import select
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import socket
import struct
import subprocess
import sys
import threading
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from udp_client import LIMIT, PLAIN, datagram, decode, encode, exact, frame, free_port, pattern


def family(ip):
    return socket.AF_INET6 if ':' in ip else socket.AF_INET


def show(value):
    return f'{len(value)} bytes {value[:32]}' if isinstance(value, bytes) else value


def same(found, expected, name):
    assert found == expected, f'{name}: {show(found)}, expected {show(expected)}'


def reply(connection):
    """The address, port and size of a positive SOCKS reply."""
    head = exact(connection, 4)
    same(head[:3], b'\5\0\0', 'reply')
    data = head[3:] + exact(connection, 6 if head[3] == 1 else 18)
    return *decode(data)[0], 3 + len(data)


def answer(data):
    return data[::-1] + b'END'


class Host:
    """The server and what its statistics must show."""

    def __init__(self, binary, out, workers=4, auth=False, udp_listen=None, port=None):
        out.mkdir(parents=True, exist_ok=True)
        self.port = free_port() if port is None else port
        config = out / 'config.yml'
        config.write_text(f"main:\n  workers: {workers}\n  listen-address: '::'\n  port: {self.port}\n"
                          "  udp-port: 0\n  bind-address-v4: ''\n  bind-address-v6: ''\n"
                          + (f"  udp-listen-address: '{udp_listen}'\n" if udp_listen else '')
                          + ('auth:\n  username: user\n  password: secret\n' if auth else ''))
        self.auth = auth
        self.checks = 0
        self.process = subprocess.Popen([binary, config, str(workers)], stdin=subprocess.PIPE,
                                        stdout=subprocess.PIPE)
        self.unread = b''
        try:
            same(self.line(), 'READY\n', 'start of the server')
            self.reset()
        except BaseException:
            self.process.kill()
            self.process.wait()
            self.process.stdin.close()
            self.process.stdout.close()
            raise

    def reset(self):
        self.rows = {}
        self.total = [0, 0]

    def line(self):
        deadline = time.monotonic() + LIMIT
        while b'\n' not in self.unread:
            remaining = deadline - time.monotonic()
            assert remaining > 0 and select.select([self.process.stdout], [], [], remaining)[0], 'server response timeout'
            part = os.read(self.process.stdout.fileno(), 4096)
            assert part, ('server response EOF', self.process.poll())
            self.unread += part
        line, _, self.unread = self.unread.partition(b'\n')
        return line.decode() + '\n'

    def command(self, name):
        self.process.stdin.write((name + '\n').encode())
        self.process.stdin.flush()
        return self.line().split()

    def snapshot(self):
        """The rows with bytes in their order, and the total."""
        rows = []
        for _ in range(int(self.command('clients')[1])):
            _, order, ip, received, sent = self.line().split()
            if int(received) or int(sent):
                rows.append((int(order), ip, [int(received), int(sent)]))
        return {ip: values for _, ip, values in sorted(rows)}, [int(value) for value in self.command('stats')[1:]]

    def add(self, ip, received=0, sent=0):
        """The server must have written and read this many more bytes for the address."""
        row = self.rows.setdefault(ip, [0, 0])
        for values in (row, self.total):
            values[0] += received
            values[1] += sent

    def check(self, label):
        expected = {ip: values for ip, values in self.rows.items() if any(values)}
        deadline = time.monotonic() + LIMIT
        while (actual := self.snapshot()) != (expected, self.total):
            if time.monotonic() > deadline:
                raise AssertionError(f'{label}: {actual}, expected {(expected, self.total)}')
            time.sleep(.002)
        self.checks += 1

    def open(self, source):
        client = socket.socket(family(source))
        try:
            client.settimeout(LIMIT)
            client.bind((source, 0))
            client.connect(('::1' if ':' in source else '127.0.0.1', self.port))
            return client
        except BaseException:
            client.close()
            raise

    def negotiate(self, client, source):
        if self.auth:
            client.sendall(b'\x05\x01\x02')
            same(exact(client, 2), b'\x05\x02', 'chosen method')
            client.sendall(b'\x01\x04user\x06secret')
            same(exact(client, 2), b'\x01\x00', 'login')
            self.add(source, 4, 16)
        else:
            client.sendall(b'\x05\x01\x00')
            same(exact(client, 2), b'\x05\x00', 'chosen method')
            self.add(source, 2, 3)

    def control(self, source):
        """A client connection after the method negotiation."""
        client = self.open(source)
        try:
            self.negotiate(client, source)
            return client
        except BaseException:
            client.close()
            raise

    def connect(self, source, ip, port, command=1, domain=False, client=None):
        """A given client is a stream that already leads to the worker which gets the request."""
        client = client or self.open(source)
        try:
            self.negotiate(client, source)
            request = bytes([5, command, 0]) + encode(ip, port, domain)
            client.sendall(request)
            relay = reply(client)
            self.add(source, relay[2], len(request))
            return client, relay
        except BaseException:
            client.close()
            raise

    def close(self):
        primary = sys.exc_info()[1]
        try:
            if self.process.poll() is None:
                try:
                    self.process.stdin.write(b'quit\n')
                    self.process.stdin.flush()
                    self.process.wait(timeout=5)
                except (OSError, subprocess.TimeoutExpired):
                    self.process.kill()
                    self.process.wait(5)
                    raise
            same(self.process.returncode, 0, 'exit code of the server')
        except (OSError, subprocess.SubprocessError, AssertionError) as cleanup:
            if primary is None:
                raise
            primary.add_note(str(cleanup))
        finally:
            self.process.stdin.close()
            self.process.stdout.close()


class Echo:
    """A service that reverses each datagram or length-prefixed stream."""

    def __init__(self, ip, udp=False):
        self.ip = ip
        self.socket = datagram(ip) if udp else socket.create_server((ip, 0), family=family(ip))
        self.socket.settimeout(.1)
        self.port = self.socket.getsockname()[1]
        self.running = True
        self.error = None
        self.thread = threading.Thread(target=self.run, args=(self.datagram if udp else self.stream,))
        self.thread.start()

    def run(self, serve):
        try:
            while self.running:
                try:
                    serve()
                except socket.timeout:
                    pass
        except Exception as error:
            self.error = error

    def datagram(self):
        data, peer = self.socket.recvfrom(65536)
        self.socket.sendto(answer(data), peer)

    def stream(self):
        connection, _ = self.socket.accept()
        with connection:
            connection.settimeout(LIMIT)
            data = exact(connection, int.from_bytes(exact(connection, 4), 'big'))
            connection.sendall(answer(data))
            connection.shutdown(socket.SHUT_WR)
            while connection.recv(256):
                pass

    def __enter__(self):
        return self

    def __exit__(self, *error):
        self.running = False
        self.thread.join()
        self.socket.close()
        if self.error:
            raise self.error


def exchange(host, client, relay, source, service, data):
    """One datagram through the relay and its answer, with their SOCKS headers."""
    packet = PLAIN + encode(service.ip, service.port) + data
    client.sendto(packet, relay[:2])
    response, _ = client.recvfrom(65536)
    same(response[10 if response[3] == 1 else 22:], answer(data), f'answer to {source}')
    host.add(source, len(response), len(packet))
    host.add(service.ip, len(data), len(data) + 3)


def tcp_streams(host, source, ip):
    with Echo(ip) as service:
        for size in (0, 1, 1000, 64000):
            data = pattern(size)
            with host.connect(source, ip, service.port, domain=':' not in ip)[0] as client:
                client.sendall(struct.pack('!I', size) + data)
                client.shutdown(socket.SHUT_WR)
                same(exact(client, size + 3), answer(data), f'answer to {source}')
                same(client.recv(1), b'', 'after the answer')
            host.add(source, size + 3, size + 4)
            host.add(ip, size + 4, size + 3)
            host.check(f'TCP {source} to {ip}, {size} bytes')


def both_roles(host, a, b):
    """A sends 1000 bytes to a service of the client B, which answers with 200 bytes."""
    with socket.create_server((b, 0)) as listener, host.control(b):
        client, _ = host.connect(a, b, listener.getsockname()[1])
        service, _ = listener.accept()
        with client, service:
            host.check(f'{a} connected to {b}')
            before = host.snapshot()
            client.sendall(b'A' * 1000)
            same(exact(service, 1000), b'A' * 1000, f'data for {b}')
            service.sendall(b'B' * 200)
            same(exact(client, 200), b'B' * 200, f'data for {a}')
            host.add(a, 200, 1000)
            host.add(b, 1000, 200)
            host.check(f'data between {a} and {b}')
            after = host.snapshot()
    for name, index, difference in ((a, 0, [200, 1000]), (b, 0, [1000, 200]), ('total', 1, [1200, 1200])):
        old, new = (point[index] if index else point[index][name] for point in (before, after))
        same([y - x for x, y in zip(old, new)], difference, f'growth of {name}')


def idle_stream(host, source, ip):
    """The server moves the stack of a session away that is idle for a second."""
    with socket.create_server((ip, 0), family=family(ip)) as listener:
        client, _ = host.connect(source, ip, listener.getsockname()[1])
        service, _ = listener.accept()
        with client, service:
            for pause in (0, 1.3, 1.3):
                time.sleep(pause)
                client.sendall(b'request')
                same(exact(service, 7), b'request', f'request after {pause} s')
                service.sendall(b'longer answer')
                same(exact(client, 13), b'longer answer', f'answer after {pause} s')
                host.add(source, 13, 7)
                host.add(ip, 7, 13)
                host.check(f'TCP {source} to {ip} after {pause} s')


def all_workers(host, source, ip):
    """One stream passes all workers in turn, so that they transfer and count at the same time.

    Each worker has its own port here, because some systems give all clients of a port to one worker.
    """
    host.port, *others = map(int, host.command('ports'))
    client, links = None, []
    with socket.create_server((ip, 0), family=family(ip)) as listener:
        for target in [('127.0.0.1', port) for port in others] + [(ip, listener.getsockname()[1])]:
            client, _ = host.connect(source, *target, client=client)
            links.append(sum(host.rows[source]))  # What passed before there was this connection.
        service, _ = listener.accept()
        service.settimeout(LIMIT)

    def send(connection, blocks):
        for _ in range(blocks):
            connection.sendall(bytes(1 << 20))
        connection.shutdown(socket.SHUT_WR)

    def receive(connection, blocks):
        same(sum(iter(lambda: len(connection.recv(1 << 16)), 0)), blocks << 20, 'length of the stream')

    with client, service, ThreadPoolExecutor() as pool:
        for job in [pool.submit(send, client, 32), pool.submit(receive, service, 32),
                    pool.submit(send, service, 24), pool.submit(receive, client, 24)]:
            job.result()
    host.add(source, 24 << 20, 32 << 20)
    host.add(ip, 32 << 20, 24 << 20)
    for before in links[:-1]:
        carried = sum(host.rows[source]) - before  # Counted by both workers of the connection.
        host.add('127.0.0.1', carried, carried)
    host.check(f'stream through {len(links)} workers')


def udp_datagrams(host, source, ip):
    with Echo(ip, udp=True) as service, datagram(source) as client:
        control, relay = host.connect(source, '::' if ':' in source else '0.0.0.0', 0, command=3)
        with control:
            for size in (0, 1, 64, 1499, 1500, 1501, 2000, 48001, 64000):
                exchange(host, client, relay, source, service, pattern(size))
                host.check(f'UDP {source} to {ip}, {size} bytes')
            # The server reads what it rejects, and what a client writes to the control connection.
            rejected = b'\x00\x00\x01' + encode(ip, service.port) + b'fragment'
            client.sendto(rejected, relay[:2])
            host.add(source, 0, len(rejected))
            host.check(f'rejected datagram of {source}')
            control.sendall(b'x')
            host.add(source, 0, 1)
            host.check(f'control byte of {source}')
            exchange(host, client, relay, source, service, b'after the control byte')
            host.check(f'UDP {source} to {ip} after a control byte')


def udp_over_tcp(host, source, ip):
    with Echo(ip, udp=True) as service:
        client, _ = host.connect(source, '0.0.0.0', 0, command=5)
        with client:
            for size in (0, 64, 2001):
                data = pattern(size)
                request = frame(encode(ip, service.port), data)
                client.sendall(request)
                length, header = struct.unpack('!HB', exact(client, 3))
                same(exact(client, header - 3 + length)[header - 3:], answer(data), f'answer to {source}')
                host.add(source, header + length, len(request))
                host.add(ip, size, size + 3)
                host.check(f'UDP over TCP, {size} bytes')
            incomplete = b'\x00\x0a\x0a\x01\x7f'
            client.sendall(incomplete)
            client.shutdown(socket.SHUT_WR)
            host.add(source, 0, len(incomplete))
            host.check('incomplete UDP over TCP frame')


def rejected_negotiation(host, source):
    """Only the version and the method count are read before the refusal."""
    with host.open(source) as client:
        client.sendall(b'\x04\x01extra')
        same(exact(client, 2), b'\x05\xff', 'chosen method')
    host.add(source, 2, 2)
    host.check('rejected negotiation')


def direct_traffic(host, source, ip):
    with Echo(ip) as service, socket.create_connection((ip, service.port), LIMIT, (source, 0)) as client:
        client.sendall(b'\x00\x00\x00\x03abc')
        client.shutdown(socket.SHUT_WR)
        same(exact(client, 6), answer(b'abc'), 'direct answer')
    host.check('traffic outside the server')


def fixed_udp_peer(host):
    """The UDP peer may have another address than the control connection."""
    with Echo('127.0.0.4', udp=True) as service:
        for peer in ('127.0.0.3', '::1'):
            with datagram(peer) as client:
                control, relay = host.connect('127.0.0.2', peer, client.getsockname()[1], command=3)
                with control:
                    exchange(host, client, relay, peer, service, b'other address')
                    host.check(f'UDP of {peer} for 127.0.0.2')


def suite(binary, out, workers, auth):
    host = Host(binary, out, workers, auth)
    try:
        both_roles(host, '127.0.0.2', '127.0.0.3')
        # Two clients that are destinations of each other at the same time.
        with host.control('127.0.0.2'), host.control('127.0.0.3'):
            host.check('two clients')
            for source, ip in (('127.0.0.2', '127.0.0.3'), ('127.0.0.3', '127.0.0.2'), ('127.0.0.2', '::1'),
                               ('::1', '127.0.0.3'), ('127.0.0.2', '127.0.0.2')):
                tcp_streams(host, source, ip)
                udp_datagrams(host, source, ip)
            udp_over_tcp(host, '127.0.0.2', '127.0.0.3')
            idle_stream(host, '127.0.0.2', '127.0.0.3')
            rejected_negotiation(host, '127.0.0.4')
        host.check('closed sessions')
        direct_traffic(host, '127.0.0.2', '127.0.0.3')
    finally:
        host.close()
    fixed = Host(binary, out / 'fixed', workers, auth, udp_listen='::')
    try:
        fixed_udp_peer(fixed)
    finally:
        fixed.close()
    chain = Host(binary, out / 'chain', workers, auth, port=0)
    try:
        all_workers(chain, '127.0.0.2', '127.0.0.3')
    finally:
        chain.close()
    print(f'PASS network: workers {workers}, auth {auth}, {host.checks + fixed.checks + chain.checks} checks, '
          f'total {host.total}')


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--host', type=Path, required=True)
    parser.add_argument('--out', type=Path, required=True)
    parser.add_argument('--workers', type=int, nargs='+', default=[1, 4, 8])
    options = parser.parse_args()
    if any(not 1 <= count <= 64 for count in options.workers):
        parser.error('--workers must be between 1 and 64')
    for count in options.workers:
        for auth in (False, True):
            suite(options.host.resolve(), options.out / f'w{count}-auth{int(auth)}', count, auth)
