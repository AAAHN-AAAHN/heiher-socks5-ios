"""Programs that run the app's own sources on this computer, and SOCKS5 clients for their server."""
import contextlib
import json
import os
from pathlib import Path
import random
import re
import select
import shutil
import socket
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
HERE = Path(__file__).parent
LINUX = sys.platform != 'darwin'
LIMIT = 6  # Seconds in which an expected state must be reached.


def libraries(core):
    return [core / 'bin/libhev-socks5-server.a', core / 'third-part/yaml/bin/libyaml.a',
            core / 'third-part/hev-task-system/bin/libhev-task-system.a']


def swift(folder, program, app, tests, core=None):
    """Compile app sources with test sources, and link the engine unless the tests stand in for it.

    Linux has no SwiftUI. UIHost.swift supplies the types that the app sources take from it;
    a branch that uses more of Apple's frameworks passes a file with the rest among its tests.
    """
    copies = folder / (program + '-sources')
    copies.mkdir(parents=True)
    sources, engine = list(tests), []
    for name in app:
        code = (ROOT / 'Socks5' / name).read_text()
        if core is None:
            code = code.replace('import HevSocks5Server\n', '')
        if LINUX:
            code = re.sub(r'^import (?!Darwin|Foundation|Glibc|HevSocks5Server)\w+$', 'import Foundation', code, flags=re.M)
            code = code.replace('@main\n', '').partition('#Preview')[0]
        sources.append(copies / Path(name).name)
        sources[-1].write_text(code)
    if LINUX:
        sources.append(HERE / 'UIHost.swift')
    if core is not None:
        shutil.copy(core / 'src/hev-main.h', copies)
        (copies / 'module.modulemap').write_text('module HevSocks5Server { header "hev-main.h" export * }\n')
        engine = ['-I', copies, *libraries(core), '-Xlinker', '-lpthread']
    subprocess.run(['swiftc', '-swift-version', '5', '-strict-concurrency=complete', '-warnings-as-errors',
                    *map(str, sources + engine), '-o', str(folder / program)], check=True, timeout=240)
    return folder / program


class Host:
    """The controller and the engine in a process of their own."""

    def __init__(self, program, log):
        self.process = subprocess.Popen([program], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=log)

    def __enter__(self):
        return self

    def turn(self, *intents):
        """Apply intents within one main-actor turn and return the state after it."""
        self.process.stdin.write((json.dumps(intents) + '\n').encode())
        self.process.stdin.flush()
        deadline = time.monotonic() + LIMIT
        line = bytearray()
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0 or not select.select([self.process.stdout], [], [], remaining)[0]:
                raise TimeoutError('The controller does not answer')
            part = os.read(self.process.stdout.fileno(), 4096)
            if not part:
                raise RuntimeError(f'The controller ended with {self.process.poll()}')
            line.extend(part)
            if line.endswith(b'\n'):
                return json.loads(line)

    def apply(self, options, **intent):
        return self.turn(intent_for(options, **intent))

    def __exit__(self, failure, *_):
        """The end of the input stops the server and the process."""
        try:
            self.process.stdin.close()
            try:
                status = self.process.wait(LIMIT)
            except subprocess.TimeoutExpired:
                self.process.kill()
                status = self.process.wait(LIMIT)
            if status:
                raise RuntimeError(f'The controller ended with {status}')
        except (RuntimeError, OSError, subprocess.SubprocessError) as error:
            if failure is None:
                raise
            sys.stderr.write(str(error) + '\n')
        finally:
            self.process.stdout.close()


def intent_for(options, running=True, start=False, pause=0):
    """A pause in milliseconds keeps a finished engine call from being delivered."""
    return dict(settings=options, running=running, start=start, pause=pause)


def settings(**changes):
    """Complete server settings with a free port of the loopback interface."""
    while True:
        # No system gives one of these ports to a socket that does not ask for it.
        port = random.randrange(20000, 30000)
        with contextlib.suppress(OSError), socket.create_server(('127.0.0.1', port)):
            break
    return dict(workers='1', listenAddress='127.0.0.1', listenPort=str(port), udpListenAddress='', udpListenPort='0',
                bindIPv4Address='0.0.0.0', bindIPv6Address='::', bindInterface='', authUsername='', authPassword='',
                listenIPv6Only=False) | changes


def reach(state, condition):
    deadline = time.monotonic() + LIMIT
    while not condition():
        if time.monotonic() > deadline:
            raise TimeoutError('Not reached: ' + state)
        time.sleep(.01)


def receive(client, size):
    data = b''
    while len(data) < size:
        part = client.recv(size - len(data))
        if not part:
            raise ConnectionResetError('The server closed the connection')
        data += part
    return data


def connect(options):
    return socket.create_connection(('127.0.0.1', int(options['listenPort'])), timeout=1)


def negotiate(client, username, password):
    """Whether the server accepts these credentials, or none."""
    method = 2 if username else 0
    client.sendall(bytes([5, 1, method]))
    if receive(client, 2) != bytes([5, method]):
        return False
    if not username:
        return True
    client.sendall(b'\x01' + b''.join(bytes([len(text.encode())]) + text.encode() for text in (username, password)))
    return receive(client, 2) == b'\x01\x00'


def login(options, **changes):
    """Whether a client gets in with these settings; None without a server."""
    options = options | changes
    try:
        with connect(options) as client:
            return negotiate(client, options['authUsername'], options['authPassword'])
    except OSError:
        return None


def refused(options):
    """A closed listener refuses the connection; protocol and other errors do not prove Stop."""
    try:
        with connect(options):
            return False
    except ConnectionRefusedError:
        return True


def start(host, options):
    host.apply(options, start=True)
    reach('a server with the given credentials', lambda: login(options))


def stop(host, options):
    """The controller reports Stopped only after the engine has released the port."""
    host.apply(options, running=False)
    reach('Stopped', lambda: not host.turn()['running'])
    if not refused(options):
        raise AssertionError('The port is still open after Stop')
