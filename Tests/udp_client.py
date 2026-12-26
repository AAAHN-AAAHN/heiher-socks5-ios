"""SOCKS5 client, loopback sockets and server process of the UDP tests."""
import contextlib
import ipaddress
import json
import os
from pathlib import Path
import random
import signal
import socket
import struct
import subprocess
import sys
import threading
import time

LIMIT = 5  # Seconds that an answer may take on a busy machine.
QUIET = .15  # Seconds without a datagram that count as none.
PLAIN = b'\0\0\0'  # RSV and FRAG of a normal SOCKS5 datagram.


def pattern(size, salt=0):
    return (bytes(range(251)) * (size // 251 + 2))[salt % 251:][:size]


def encode(host, port, name=False):
    if name:
        return b'\3' + bytes([len(host)]) + host.encode() + struct.pack('!H', port)
    ip = ipaddress.ip_address(host)
    return bytes([1 if ip.version == 4 else 4]) + ip.packed + struct.pack('!H', port)


def decode(data):
    """The address at the start of the data and the bytes behind it."""
    size = {1: 4, 4: 16}[data[0]]
    host = str(ipaddress.ip_address(data[1:1 + size]))
    return (host, struct.unpack('!H', data[1 + size:3 + size])[0]), data[3 + size:]


def frame(address, payload):
    """A datagram of UDP in TCP."""
    return struct.pack('!HB', len(payload), 3 + len(address)) + address + payload


def largest(host, name=False):
    """The largest payload that fits behind its SOCKS5 header into one datagram."""
    return (65527 if ':' in host else 65507) - len(PLAIN + encode(host, 0, name))


def exact(stream, size):
    data = b''
    while len(data) < size:
        part = stream.recv(size - len(data))
        if not part:
            raise EOFError(f'The stream ended after {len(data)} of {size} bytes')
        data += part
    return data


def datagram(host, port=0):
    """A bound UDP socket that can send and queue the largest datagrams."""
    sock = socket.socket(socket.AF_INET6 if ':' in host else socket.AF_INET, socket.SOCK_DGRAM)
    try:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 256 * 1024)
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 512 * 1024)
        sock.settimeout(LIMIT)
        sock.bind((host, port))
        return sock
    except BaseException:
        sock.close()
        raise


def free_port():
    """A port without a listener that no system gives to a socket without a chosen one."""
    while True:
        port = random.randrange(20000, 30000)
        try:  # A bound socket would be inherited by a process that another thread starts, and block the port.
            socket.create_connection(('127.0.0.1', port), LIMIT).close()
        except ConnectionRefusedError:
            return port


def arrival(sock, what):
    """The next datagram and its sender."""
    try:
        return sock.recvfrom(70000)
    except socket.timeout:
        raise AssertionError(f'{what} did not arrive within {sock.gettimeout()} seconds') from None


def extra(sock):
    """The datagrams that still arrive until the socket is quiet."""
    found = []
    sock.settimeout(QUIET)
    with contextlib.suppress(socket.timeout):
        while True:
            found.append(sock.recv(70000))
    sock.settimeout(LIMIT)
    return found


def expect(sock, payloads, what):
    """Exactly these datagrams arrive, in this order."""
    found = [arrival(sock, f'{what}: datagram {index + 1} of {len(payloads)}')[0]
             for index in range(len(payloads))] + extra(sock)
    assert found == payloads, '{}: {} instead of {}'.format(
        what, *([(len(data), data[:24]) for data in items] for items in (found, payloads)))


def request(control, command, address):
    """Greeting and request without authentication. Returns the reply code and the bound address."""
    control.sendall(b'\5\1\0')
    assert exact(control, 2) == b'\5\0', 'The greeting was refused'
    control.sendall(bytes([5, command, 0]) + address)
    version, reply, reserved, kind = exact(control, 4)
    assert (version, reserved) == (5, 0), 'Invalid reply'
    bound, _ = decode(bytes([kind]) + exact(control, {1: 6, 4: 18}[kind]))
    return reply, bound


def accepted(control, command, address):
    """A request that the server accepts. Returns the bound address."""
    reply, bound = request(control, command, address)
    assert reply == 0, f'Command {command} was answered with REP {reply}'
    return bound


def answer(udp, destination, payload):
    """The client gets one answer with the address of the destination."""
    data, _ = arrival(udp, f'An answer of {len(payload)} bytes')
    source, received = decode(data[3:])
    assert data[:3] == PLAIN and source == destination.getsockname()[:2], f'Wrong header {data[:22]}'
    assert received == payload, f'An answer of {len(payload)} bytes arrived as {len(received)} other ones'


def framed_answer(control, destination, payload):
    """The same for a client of UDP in TCP."""
    size, header = struct.unpack('!HB', exact(control, 3))
    source, _ = decode(exact(control, header - 3))
    assert (size, source) == (len(payload), destination.getsockname()[:2]), 'Wrong frame header'
    assert exact(control, size) == payload, 'Changed answer'


def roundtrip(udp, destination, payload, answered=None, name=False):
    """A request reaches the destination unchanged and its answer the client. Returns the relay address."""
    udp.send(PLAIN + encode(*destination.getsockname()[:2], name) + payload)
    received, relay = arrival(destination, f'A request of {len(payload)} bytes')
    assert received == payload, f'A request of {len(payload)} bytes arrived as {len(received)} other ones'
    answered = payload if answered is None else answered
    destination.sendto(answered, relay)
    answer(udp, destination, answered)
    return relay


def ended(control, limit):
    """Seconds until the server closes the control connection, or None."""
    started = time.monotonic()
    control.settimeout(limit)
    try:
        assert control.recv(1) == b'', 'Data on the control connection'
    except ConnectionResetError:
        pass
    except socket.timeout:
        return None
    return time.monotonic() - started


def finish(control):
    """End an association and wait until the server has closed its sockets. The control connection is the last one."""
    with contextlib.suppress(OSError):  # It may have ended before.
        control.shutdown(socket.SHUT_WR)
        assert ended(control, LIMIT) is not None, 'The association does not end with its control connection'


class Server:
    """A server process with the configuration that the application writes for its default values, except for the ports."""

    def __init__(self, binary, directory, fixed=False, main=None, misc=None):
        """A fixed UDP port is the one of TCP. main and misc change or add options."""
        self.port = free_port()
        self.main = {'workers': 4, 'port': self.port, 'listen-address': '::', 'listen-ipv6-only': False,
                     'udp-port': self.port if fixed else 0, 'udp-listen-address': '',
                     'bind-address-v4': '0.0.0.0', 'bind-address-v6': '::', 'bind-interface': '', **(main or {})}
        auth = {'username': '', 'password': ''}
        config = Path(directory) / f'{self.port}.yml'
        config.write_text(json.dumps({'main': self.main, 'auth': auth, 'misc': misc or {}}))  # JSON is YAML, too.
        self.command = [str(binary), str(config)]
        self.log = config.with_suffix('.log')
        self.lock = threading.Lock()

    def __enter__(self):
        with self.log.open('wb') as stream:
            self.process = subprocess.Popen(self.command, stdout=stream, stderr=stream)
        for _ in range(250):
            try:
                with socket.create_connection(('127.0.0.1', self.port), LIMIT) as control:
                    # The first connection fills the class tables of the engine without a lock, so it must be alone.
                    control.shutdown(socket.SHUT_WR)
                    while control.recv(256):
                        pass
                return self
            except socket.timeout:
                break
            except OSError:  # The server does not listen yet.
                time.sleep(.02)
            if self.process.poll() is not None:
                break
        code = self.process.poll()
        self.process.kill()
        self.process.wait()
        raise RuntimeError(f'The server does not answer (exit code {code}): ' + self.log.read_text())

    def __exit__(self, failure, error, _):
        result = self.process.poll()
        self.process.kill()
        self.process.wait()
        if result is not None:
            message = f'The server ended by itself ({result}): ' + self.log.read_text()
            if failure is None:
                raise AssertionError(message)
            error.add_note(message)

    @contextlib.contextmanager
    def associate(self, host='127.0.0.1', known=False, hint=None):
        """Control connection and connected UDP socket. Only a known client names its UDP port."""
        with socket.create_connection((host, self.port), LIMIT) as control, datagram(host) as udp:
            wildcard = '::' if ':' in host else '0.0.0.0'
            address = udp.getsockname()[:2] if known else (hint or wildcard, 0)
            relay = accepted(control, 3, encode(*address))
            assert relay[0] == (self.main['udp-listen-address'] or host) and relay[1], f'Wrong relay {relay}'
            udp.connect((host, relay[1]))
            yield control, udp
            if self.main['udp-port']:
                finish(control)  # The next association shares the port, which this one holds until its end.

    @contextlib.contextmanager
    def stopped(self):
        """What is sent meanwhile waits in the queues of the server."""
        with self.lock:
            self.process.send_signal(signal.SIGSTOP)
            try:
                os.waitpid(self.process.pid, os.WUNTRACED)
                yield
            finally:
                self.process.send_signal(signal.SIGCONT)

    def cpu(self):
        """Seconds of CPU time used so far."""
        if sys.platform == 'linux':
            fields = Path(f'/proc/{self.process.pid}/stat').read_text().rpartition(')')[2].split()
            return (int(fields[11]) + int(fields[12])) / os.sysconf('SC_CLK_TCK')
        text = subprocess.check_output(['ps', '-o', 'time=', '-p', str(self.process.pid)], text=True)
        minutes, _, seconds = text.strip().rpartition(':')
        return int(minutes) * 60 + float(seconds)
