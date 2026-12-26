"""The production service through the app's server to a real receiver on UDP port 7."""
import functools
import ipaddress
import itertools
import json
import os
import select
import socket
import subprocess
import sys
import time

from UDPEchoSchedulerTests import gaps, on_time
from udp_echo_peer import Probe, addresses

USER = ('test-user', 'test-password')
CLOSED = 'SOCKS5 control connection closed.'
UDP_PORTS = itertools.count(20_000)     # Below the ports that systems give out themselves.


class Server:
    """The app's server in a process of its own, with the address that it reports.

    The configuration has the form and, except for the ports, the defaults of the app's server screen.
    """

    def __init__(self, build, name, listen='::', workers=4, udp_listen='', udp_port=None, credentials=None, misc='',
                 outgoing=('0.0.0.0', '::')):
        self.configuration = build.out / (name + '.yml')
        self.credentials = credentials
        self.ipv4 = '.' in udp_listen
        username, password = credentials or ('', '')
        self.text = f"""\
  workers: {workers}
  listen-address: '{listen}'
  udp-port: {next(UDP_PORTS) if udp_port is None else udp_port}
  udp-listen-address: '{udp_listen}'
  listen-ipv6-only: false
  bind-address-v4: '{outgoing[0]}'
  bind-address-v6: '{outgoing[1]}'
  bind-interface: ''
auth:
  username: '{username}'
  password: '{password}'
{misc}"""
        self.process = subprocess.Popen([str(build.server), str(self.configuration)],
                                        stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        try:
            self.start()
        except BaseException as error:
            self.close(error)
            raise

    def ask(self, command):
        self.process.stdin.write((command + '\n').encode())
        self.process.stdin.flush()
        deadline = time.monotonic() + 20
        line = bytearray()
        while True:
            remaining = deadline - time.monotonic()
            assert remaining > 0 and select.select([self.process.stdout], [], [], remaining)[0], ('the server did not', command)
            part = os.read(self.process.stdout.fileno(), 4096)
            assert part, ('the server ended with', self.process.poll())
            line.extend(part)
            if line.endswith(b'\n'):
                return json.loads(line)

    def start(self, port=0):
        self.configuration.write_text(f'main:\n  port: {port}\n' + self.text)
        listener = self.ask('start')
        host = ipaddress.ip_address(listener['address'])
        host = getattr(host, 'ipv4_mapped', None) or host
        if host.is_unspecified:     # As Socks5ServerEndpoint does.
            host = '127.0.0.1' if host.version == 4 or self.ipv4 else '::1'
        self.host, self.port = str(host), listener['port']
        # The first two connections at once can end the original engine, so let it finish this one before the test.
        with socket.create_connection((self.host, self.port), 5) as first:
            first.shutdown(socket.SHUT_WR)
            while first.recv(8):
                pass

    def stop(self):
        self.ask('stop')

    def __enter__(self):
        return self

    def close(self, primary=None):
        try:
            self.process.stdin.close()
            try:
                status = self.process.wait(20)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait(5)
                raise
            if status:
                raise RuntimeError(f'The native server ended with {status}')
        except (OSError, subprocess.SubprocessError, RuntimeError) as error:
            if primary is None:
                raise
            primary.add_note(str(error))
        finally:
            self.process.stdout.close()

    def __exit__(self, _, error, __):
        self.close(error)


def answers(client):
    """Replies that came back from port 7 through the server."""
    return sum(count in (-11, -23) for _, count in client.io)


def exchange(build, name, targets, **options):
    """Both ends agree on every datagram, and nothing follows Off."""
    sizes = {23 if ':' in target else 11 for target in targets.split(',')}
    with Server(build, name, **options) as server, Probe(build.probe) as client:
        client.ask(client.server(server), 'on 20 ' + targets)
        client.until(lambda: all(sum(count == -size for _, count in client.io) >= 5 for size in sizes))
        client.ask('off')
        client.wait(0.2)
        assert client.text == 'Off' and client.count == len(client.sends) and client.connections == len(sizes)
        assert 'Sending UDP Echo' in [text for _, text, _ in client.states]
        assert {count for _, count in client.io if count in (11, 23)} == sizes
        server.stop()


def wrong_password(build):
    with Server(build, 'password', credentials=USER) as server, Probe(build.probe) as client:
        server.credentials = USER[0], 'wrong'
        client.ask(client.server(server), 'on 20 127.0.0.1')
        client.until(lambda: client.text == 'SOCKS5 authentication failed.')
        assert not client.sends
        server.credentials = USER
        client.ask(client.server(server))
        client.until(lambda: answers(client) >= 3)


def restart(build):
    with Server(build, 'restart', credentials=USER) as server, Probe(build.probe) as client:
        client.ask(client.server(server), 'on 50 127.0.0.1,::1')
        client.until(lambda: answers(client) >= 6)

        # The listener comes back at the same address, unnoticed by the app: the service finds it.
        server.stop()
        client.until(lambda: client.text == CLOSED)
        # The association of the other family can end a moment later.
        client.wait(0.1)
        sent = len(client.sends)
        client.wait(0.3)
        assert len(client.sends) == sent
        server.start(server.port)
        answered = answers(client)
        client.until(lambda: answers(client) >= answered + 6)

        # The app reports the end and the next start, which has a new address.
        client.ask('no-server')
        server.stop()
        client.wait(0.1)
        sent = len(client.sends)
        client.wait(0.3)
        assert len(client.sends) == sent and client.text == 'Waiting for SOCKS5 server'
        server.start()
        client.ask(client.server(server))
        answered = answers(client)
        client.until(lambda: answers(client) >= answered + 6)


def pauses(build, name, period, rounds, connections, misc=''):
    """Every round is answered at its time, although the server ends unused associations."""
    with Server(build, name, misc=misc) as server, Probe(build.probe) as client:
        client.ask(client.server(server), f'on {period} 127.0.0.1')
        client.until(lambda: answers(client) >= rounds, rounds * period / 1000)
        on_time([at - client.sends[0] for at in client.sends[:rounds]],
                [round * period / 1000 for round in range(rounds)], 0.3)
        assert client.connections == connections, client.connections
        assert not client.other_texts, client.other_texts


def suspension(build):
    """After a suspension that outlasts the unused association the rounds go on in time and without an error."""
    with Server(build, 'suspension') as server, Probe(build.probe) as client:
        client.ask(client.server(server), 'on 1500 127.0.0.1')
        client.until(lambda: answers(client) >= 2)
        client.suspend(61)
        resumed = time.monotonic()
        client.until(lambda: client.sends[-1] > resumed + 1.5 and answers(client) == len(client.sends))
        # Every pause is a whole number of periods, at least one.
        periods = [gap / 1.5 for gap in gaps(client.sends)]
        assert all(abs(count - max(1, round(count))) < 0.2 for count in periods), client.sends
        assert client.connections == 2, client.connections
        assert not client.other_texts, client.other_texts


def arrival(build):
    """Rounds of long lists arrive completely, up to 16,384 datagrams per second on one association."""
    receiver = build.receiver
    before = receiver.ask('drop')['counts']['4']

    def arrived():
        return receiver.ask()['counts']['4'] - before

    with Server(build, 'arrival') as server, Probe(build.probe) as client:
        client.ask(client.server(server))
        for count, period in ((1, 1000), (1000, 1000), (4000, 1000), (16_384, 1000), (65_536, 5000)):
            goal = len(client.sends) + 2 * count
            client.ask(f'on {period} ' + ','.join(addresses(count)))
            try:
                client.until(lambda: len(client.sends) >= goal and arrived() == len(client.sends), period / 500 + 5)
            except AssertionError as error:
                counts = f'{len(client.sends)} sent, {arrived()} arrived'
                raise AssertionError(f'{count} destinations per {period} ms: {counts}') from error
        # More than a relay is meant to take: what the system drops is not repeated, and still counts as sent.
        sent, reached = len(client.sends), arrived()
        client.ask('on 1000 ' + ','.join(addresses(65_536)))
        client.until(lambda: len(client.sends) >= sent + 2 * 65_536)
        client.ask('on 60000 127.0.0.1')
        client.wait(1)
        sent, reached = len(client.sends) - sent, arrived() - reached
        print(f'65,536 destinations per second: {reached} of {sent} datagrams arrived', flush=True)
        assert client.count == len(client.sends) and client.connections == 1
    receiver.ask('reply')


def tests(build):
    exchanges = {
        'server': dict(),
        'server with credentials': dict(credentials=USER),
        'server IPv4': dict(listen='127.0.0.1', workers=1),
        'server IPv6': dict(listen='::1', workers=1, credentials=USER),
        'server 0.0.0.0': dict(listen='0.0.0.0', udp_listen='::', workers=2),
        'server IPv4, UDP on both': dict(listen='127.0.0.1', udp_listen='::', udp_port=0),
        'server on both, UDP on IPv4': dict(udp_listen='127.0.0.1', udp_port=0),
        'server on both, UDP on all': dict(udp_listen='::', udp_port=0, credentials=USER),
        'server with outgoing addresses': dict(outgoing=('127.0.0.1', '::1')),
    }
    found = {
        **{name: functools.partial(exchange, targets='127.0.0.1,::1', **options)
           for name, options in exchanges.items()},
        'server with an IPv4 target': functools.partial(exchange, targets='127.0.0.1'),
        'server with an IPv6 target': functools.partial(exchange, targets='::1'),
        'server pause above its limit': functools.partial(pauses, period=61_000, rounds=3, connections=3),
        'server pause below its limit': functools.partial(pauses, period=54_000, rounds=3, connections=1),
        'server pause above former renewal threshold':
            functools.partial(pauses, period=57_000, rounds=3, connections=1),
        # A reply 2 s or more after the start lifts this limit. Here replies come after one or five seconds.
        'server with a limit of 10 s': functools.partial(pauses, period=11_000, rounds=5, connections=5,
                                                         misc='misc:\n  udp-new-timeout: 10000\n'),
    }
    found = {name: functools.partial(test, build, name.replace(' ', '-').replace(',', ''))
             for name, test in found.items()}
    return {**found, 'server refuses a password': functools.partial(wrong_password, build),
            'server restart': functools.partial(restart, build),
            'server pause by a suspension': functools.partial(suspension, build)}


def loads(build):
    """Linux only: other systems have one IPv4 loopback address."""
    return {'server arrival': functools.partial(arrival, build)} if sys.platform == 'linux' else {}
