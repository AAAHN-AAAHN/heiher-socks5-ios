#!/usr/bin/env python3
"""The actual controller and the built engine with real clients on the loopback interface.

This proves nothing about an iPhone, a VPN or background execution. The engine needs IPv6.
"""
import argparse
import contextlib
from pathlib import Path
import socket
import struct
import subprocess
import time

from host import HERE, LIMIT, Host, connect, intent_for, libraries, login, refused, negotiate, reach, receive, settings, start, stop, swift

TEXT = ("u' :#[]{}/\\\u00e9\u00ad", "p'\u0301 '\u20e3 \uac00\u200c\U0001f468\u200d\U0001f469")


def probe(core, out, name, *flags):
    subprocess.run(['clang', '-std=gnu11', '-O1', '-Wall', '-Werror', '-pthread', *flags,
                    *[f'-I{core / path}' for path in ('src', 'src/misc', 'src/core/include',
                                                      'third-part/hev-task-system/include')],
                    HERE / (name + '.c'), *libraries(core), '-o', out / name], check=True, timeout=120)
    return out / name


def quit_requests(core, out):
    program = probe(core, out, 'startup_probe', '-fsanitize=address,undefined', '-fno-sanitize-recover=all')
    for workers in ('1', '4', '64'):
        subprocess.run([program, workers, settings()['listenPort']], check=True, timeout=60)
        print(f'PASS: {workers} workers: a quit request before, during or after a start ends exactly the server it is for; '
              'the handlers of a crash stay; an address without a result only fails its start')


def parsed_configuration(host, core, out):
    program = probe(core, out, 'configuration_probe')
    for options in (settings(workers='4', listenAddress='::', listenPort='1080', udpListenPort='1080'),
                    settings(workers='64', udpListenAddress='::1', bindIPv4Address='127.0.0.2', bindIPv6Address='::1',
                             bindInterface="if'\u0301 #0", authUsername=TEXT[0], authPassword=TEXT[1], listenIPv6Only=True)):
        path = out / 'configuration.yml'
        path.write_text(host.apply(options, running=False)['configuration'])
        found = subprocess.run([program, path], check=True, timeout=LIMIT, stdout=subprocess.PIPE, text=True).stdout
        keys = ('workers', 'listenAddress', 'listenPort', 'udpListenAddress', 'udpListenPort', 'bindIPv4Address',
                'bindIPv6Address', 'bindInterface', 'authUsername', 'authPassword', 'listenIPv6Only')
        wanted = options | dict(udpListenPort=options['udpListenPort'] + '+0', listenIPv6Only=int(options['listenIPv6Only']))
        assert found == ''.join(f'{wanted[key]}\n' for key in keys), found
    print('PASS: the engine reads every value exactly as entered')


def credentials(host, workers):
    """Unicode text that Swift compares as equal is different to the engine and to its clients."""
    options = settings(workers=workers, authUsername='user', authPassword='\u00e9')
    start(host, options)
    assert login(options, authPassword='wrong') is False and login(options, authUsername='', authPassword='') is False
    for username, password in (('user', 'e\u0301'), ('\uac00', 'e\u0301'), ('\u1100\u1161', 'e\u0301'),
                               ('\uac00' * 85, 'x' * 255), TEXT):
        old, options = options, options | dict(authUsername=username, authPassword=password)
        host.apply(options)
        reach('the edited credentials', lambda: login(options))
        assert login(old) is False, 'The former credentials are still valid'
    for _ in range(20):
        stop(host, options)
        start(host, options)
    host.turn(*[intent_for(options, running=running, start=running) for running in (False, True) * 20])
    reach('the last of several starts', lambda: login(options))
    stop(host, options)
    print(f'PASS: {workers} workers: edited credentials are exact; every Stop frees the port for the next Start')


def failed_start(host, workers):
    options = settings(workers=workers, authUsername=TEXT[0], authPassword=TEXT[1])
    with socket.create_server(('127.0.0.1', int(options['listenPort']))):
        host.apply(options, start=True)
        reach('the failed start', lambda: not host.turn()['running'])
    # The port is free now, so a start would succeed.
    for edit in range(40):
        state = host.apply(options | dict(authPassword='x' * (edit // 2 + 1)))
        assert not state['running'] and state['status'].startswith('Server exited ('), state
    time.sleep(.1)
    assert refused(options), 'An edit started the server'
    start(host, options)
    with connect(options) as client:
        client.sendall(b'\x05\x01\x02')
        assert receive(client, 2) == b'\x05\x02'
        for _ in range(100):
            assert host.apply(options, start=True)['running']
        user, secret = (text.encode() for text in TEXT)
        client.sendall(b'\x01' + bytes([len(user)]) + user + bytes([len(secret)]) + secret)
        assert receive(client, 2) == b'\x01\x00', 'Start replaced the running server'

    invalid = options | dict(workers='0')
    host.apply(invalid)
    reach('the refused replacement', lambda: host.turn()['status'].startswith('Use 1-64'))
    for _ in range(40):
        assert not host.apply(invalid, start=True)['running']
    assert refused(options), 'A refused configuration left a server'

    options.update(authUsername='', authPassword='')
    start(host, options)
    assert login(options, authUsername='user', authPassword='secret') is False
    stop(host, options)
    for _ in range(100):
        state = host.apply(invalid, running=False, start=True)
        assert not state['running'] and state['status'] == 'Stopped', state
    assert refused(options)
    print(f'PASS: {workers} workers: only Start follows a failed or refused start; a repeated Start keeps its clients')


def relay(client, port):
    client.sendall(b'\x05\x01\x00\x01' + socket.inet_aton('127.0.0.1') + struct.pack('!H', port))
    reply = receive(client, 4)
    assert reply[:3] == b'\x05\x00\x00' and reply[3] in (1, 4), reply
    receive(client, 6 if reply[3] == 1 else 18)


def closed(client):
    client.settimeout(LIMIT)
    try:
        while client.recv(65536):
            pass
    except ConnectionError:
        pass


def active_clients(host, workers):
    options = settings(workers=workers, authUsername='user', authPassword='secret')
    start(host, options)
    stop(host, options)
    descriptors = host.turn()['descriptors']
    for replace in (False, True) * 3:
        options = settings(workers=workers, authUsername='user', authPassword='secret')
        start(host, options)
        with contextlib.ExitStack() as stack:
            echo, blocked = (stack.enter_context(socket.create_server(('127.0.0.1', 0))) for _ in range(2))
            clients = [stack.enter_context(connect(options)) for _ in range(6)]
            _, partial, method, ready, active, stalled = clients
            partial.sendall(b'\x05')
            method.sendall(b'\x05\x01\x02')
            assert receive(method, 2) == b'\x05\x02'
            method.sendall(b'\x01')
            for client in (ready, active, stalled):
                assert negotiate(client, 'user', 'secret')
            relay(active, echo.getsockname()[1])
            peer = stack.enter_context(echo.accept()[0])
            for sender, receiver in ((active, peer), (peer, active)):
                sender.sendall(b'A' * 1024)
                assert receive(receiver, 1024) == b'A' * 1024
            relay(stalled, blocked.getsockname()[1])
            stalled.settimeout(.1)
            with contextlib.suppress(TimeoutError):
                stalled.sendall(bytes(16 << 20))
                raise AssertionError('The destination does not block')
            with connect(options) as reset:
                reset.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack('ii', 1, 0))
            if replace:
                changed = options | dict(authPassword='changed')
                host.apply(changed)
                reach('the replacement', lambda: login(changed))
                assert login(options) is False
            else:
                stop(host, options)
            for client in clients:
                closed(client)
        stop(host, options)
        assert host.turn()['descriptors'] == descriptors, 'A stopped server left a descriptor'
    print(f'PASS: {workers} workers: Stop and a replacement close handshakes, a relay and a blocked relay')


def late_completion(host, workers):
    """The engine has returned by itself, but the main actor does not know it yet."""
    for case in range(4):
        with socket.create_server(('127.0.0.1', 0)) as occupied:
            failing = settings(workers=workers, listenPort=str(occupied.getsockname()[1]))
            options = settings(workers=workers)
            failed = intent_for(failing, start=True, pause=300)
            started, stopped = intent_for(options, start=True), intent_for(options, running=False)
            if case == 0:
                host.turn(failed, started)
            elif case == 1:
                host.turn(failed, stopped)
                reach('Stopped', lambda: not host.turn()['running'])
                host.turn(started)
            elif case == 2:
                host.turn(failed, stopped, started)
            else:
                host.turn(failed, started, stopped)
                reach('Stopped', lambda: not host.turn()['running'])
                time.sleep(.1)
                assert refused(options), 'A server started after the last Stop'
                continue
            reach(f'the server of case {case}', lambda: login(options))
        stop(host, options)
    print(f'PASS: {workers} workers: the last intent wins over a completion that arrives late')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--core', type=Path, required=True, help='engine sources with the built libraries')
    parser.add_argument('--out', type=Path, required=True, help='folder for programs and logs')
    arguments = parser.parse_args()
    core, out = arguments.core.resolve(), arguments.out.resolve()
    out.mkdir(parents=True, exist_ok=True)
    quit_requests(core, out)
    program = swift(out, 'native-host', ['Server/ServerSettings.swift', 'Server/ServerController.swift'],
                    [HERE / 'NativeHost.swift'], core)
    with (out / 'engine.log').open('wb') as log:
        with Host(program, log) as host:
            parsed_configuration(host, core, out)
        for workers in ('1', '4', '64'):
            with Host(program, log) as host:
                failed_start(host, workers)
                if workers != '64':
                    credentials(host, workers)
                    active_clients(host, workers)
                    late_completion(host, workers)


if __name__ == '__main__':
    main()
