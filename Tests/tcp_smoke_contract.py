#!/usr/bin/env python3
"""Exercise the real smoke script against controlled local SOCKS replies."""
import os
from pathlib import Path
import socket
import struct
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
PASS = 'PASS: actual native SOCKS5 TCP echo'


def read(sock, length):
    data = b''
    while len(data) < length:
        part = sock.recv(length - len(data))
        if not part:
            raise EOFError('Peer closed')
        data += part
    return data


def server(config, case):
    # Invoked as the executable that the smoke script launches and owns.
    Path('server.pid').write_text(str(os.getpid()))
    port = int(config.read_text().split('port: ')[1].strip())
    replies = {'ipv4': b'\x01' + bytes(4), 'ipv6': b'\x04' + bytes(16),
               'domain': b'\x03\x09localhost', 'invalid': b'\xff' + bytes(16),
               'empty-domain': b'\x03\x00'}
    with socket.socket() as listener:
        listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        listener.bind(('127.0.0.1', port))
        listener.listen()
        listener.settimeout(8)
        with listener.accept()[0] as client:
            client.settimeout(5)
            assert read(client, 3) == b'\x05\x01\x00'
            client.sendall(b'\x05\xff' if case == 'refused-method' else b'\x05\x00')
            request = read(client, 10)
            address = socket.inet_ntoa(request[4:8]), struct.unpack('!H', request[8:])[0]
            client.sendall((b'\x05\x01\x00' if case == 'refused-connect' else b'\x05\x00\x00') + replies.get(case, replies['ipv4']) + bytes(2))
            payload = read(client, 12)
            with socket.create_connection(address, 3) as echo:
                echo.settimeout(5)
                if case == 'worker-eof':
                    echo.sendall(b'bad')
                    echo.shutdown(socket.SHUT_WR)
                    assert echo.recv(12) == b''
                else:
                    echo.sendall(payload)
                    assert read(echo, 12) == payload
            client.sendall(bytes(12) if case == 'wrong-payload' else payload)


def main():
    reasons = {'invalid': 'Invalid SOCKS reply address type', 'empty-domain': 'Empty SOCKS reply domain',
               'worker-eof': 'Echo worker did not complete the round trip', 'wrong-payload': 'AssertionError',
               'refused-method': 'AssertionError', 'refused-connect': 'AssertionError'}
    for case in ('ipv4', 'ipv6', 'domain', *reasons):
        with tempfile.TemporaryDirectory(prefix='tcp-smoke-contract-') as directory:
            root = Path(directory)
            executable = root / 'server'
            executable.write_text('#!' + sys.executable + '\n' + Path(__file__).read_text())
            executable.chmod(0o755)
            result = subprocess.run([sys.executable, str(ROOT / 'Tests/tcp_smoke.py'), str(executable)],
                                    cwd=root, env=dict(os.environ, SOCKS_SMOKE_CASE=case),
                                    capture_output=True, text=True, timeout=20)
            accepted = case not in reasons
            if (result.returncode == 0) != accepted or (PASS in result.stdout) != accepted or \
                    reasons.get(case, '') not in result.stderr:
                raise RuntimeError((case, result.returncode, result.stdout, result.stderr))
            try:
                os.kill(int((root / 'server.pid').read_text()), 0)
            except ProcessLookupError:
                pass
            else:
                raise RuntimeError('Smoke left its server alive')
            print('PASS', case)


if __name__ == '__main__':
    if not __debug__:
        raise SystemExit('Assertions must be enabled')
    if len(sys.argv) == 2:
        server(Path(sys.argv[1]), os.environ['SOCKS_SMOKE_CASE'])
    else:
        main()
