#!/usr/bin/env python3
"""UDP port 7 receiver that counts Echo datagrams and answers or drops them.

As a program it is the host fixture of PeriodicUDPEchoUITests.swift: it prints the TCP port that
takes its commands and runs until SIGTERM. The native tests use the Receiver class.
"""
import json
import os
import select
import shutil
import signal
import socket
import subprocess
import sys
import time

COMMANDS = ('reply', 'drop', 'snapshot')


def receive(hosts):
    """Privileged part: owns the sockets, reads commands from stdin and answers with the counts."""
    sockets = {}
    for host in hosts:
        family = socket.AF_INET6 if ':' in host else socket.AF_INET
        channel = socket.socket(family, socket.SOCK_DGRAM)
        try:
            if family == socket.AF_INET6:
                channel.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
            elif host == '0.0.0.0':
                # Every loopback address of Linux, with room for a whole round of a long destination list.
                channel.setsockopt(socket.SOL_SOCKET, socket.SO_BINDTODEVICE, b'lo')
                channel.setsockopt(socket.SOL_SOCKET, 33, 64 << 20)     # SO_RCVBUFFORCE
            channel.bind((host, 7))
        except OSError as error:
            raise SystemExit(f'{host} UDP port 7: {error}')
        channel.setblocking(False)
        sockets[channel] = '6' if family == socket.AF_INET6 else '4'
    counts = {'4': 0, '6': 0}
    replies = valid = True
    print(json.dumps({'ready': True}), flush=True)
    while True:
        for channel in select.select([sys.stdin, *sockets], [], [])[0]:
            if channel is sys.stdin:
                command = sys.stdin.readline().strip()
                if not command:
                    return
                if command != 'snapshot':
                    replies = command == 'reply'
                print(json.dumps({'valid': valid, 'counts': counts}), flush=True)
                continue
            for _ in range(512):
                try:
                    payload, source = channel.recvfrom(65_535)
                except BlockingIOError:
                    break
                counts[sockets[channel]] += 1
                valid = valid and payload == b'\0'
                if replies:
                    channel.sendto(payload, source)


class Receiver:
    """The receiver as a child process. Only it needs the right to use a port below 1024."""

    def __init__(self, *hosts):
        command = [sys.executable, __file__, '--receive', *hosts]
        try:
            self.start(command)
        except EOFError:
            if not shutil.which('sudo'):
                raise
            self.start(['sudo', '-n', *command])

    def start(self, command):
        self.process = subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        try:
            if self.answer() != {'ready': True}:
                raise RuntimeError('The UDP receiver sent an invalid readiness response')
        except BaseException:
            self.close()
            raise

    def answer(self, limit=30):
        deadline = time.monotonic() + limit
        line = bytearray()
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0 or not select.select([self.process.stdout], [], [], remaining)[0]:
                break
            part = os.read(self.process.stdout.fileno(), 4096)
            if not part:
                break
            line.extend(part)
            if line.endswith(b'\n'):
                return json.loads(line)
        raise EOFError('The UDP port 7 receiver ended or did not answer')

    def ask(self, command='snapshot'):
        self.process.stdin.write((command + '\n').encode())
        self.process.stdin.flush()
        return self.answer()

    def close(self):
        primary = sys.exc_info()[1]
        try:
            self.process.stdin.close()
            try:
                status = self.process.wait(5)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait(5)
                raise
            if status:
                raise RuntimeError(f'The UDP port 7 receiver ended with {status}')
        except (OSError, RuntimeError, subprocess.SubprocessError) as error:
            if primary is None or isinstance(primary, SystemExit) and primary.code in (0, None):
                raise
            primary.add_note(str(error))
        finally:
            self.process.stdout.close()

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close()


def main():
    with Receiver('127.0.0.1', '::1') as receiver, socket.create_server(('127.0.0.1', 0)) as control:
        print(json.dumps({'env': {'UDP_ECHO_FIXTURE_PORT': control.getsockname()[1]}}), flush=True)
        while True:
            connection, _ = control.accept()
            with connection:
                connection.settimeout(30)
                try:
                    command = connection.recv(32).decode().strip()
                    if command in COMMANDS:
                        connection.sendall(json.dumps(receiver.ask(command)).encode() + b'\n')
                except OSError as error:
                    print('Control connection:', error, file=sys.stderr, flush=True)


if __name__ == '__main__':
    if sys.argv[1:2] == ['--receive']:
        receive(sys.argv[2:])
    else:
        signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
        main()
