"""The client's protocol: every byte of normal exchanges, refused setups and Off at every step."""
import fcntl
import os
import socket
import struct
import sys
import time

from UDPEchoSchedulerTests import on_time
from udp_echo_peer import Peer, Probe, silent

USER = ('test-user', 'test-password')
LONGEST = ('\u00fc' * 127 + 'u', '\u00fc' * 127 + 'p')     # 255 bytes each


def named(name):
    """An answer that gives the relay as a host name."""
    return lambda answer: b'\5\0\0\3' + bytes([len(name)]) + name + answer[-2:]


def burst(packet):
    """Empty, short and fragmented datagrams before the echo; a client reads and ignores them."""
    return [b'', b'\0', b'\0\0\1\1'] * 20 + [packet]


def stranger(stage, association):
    """A datagram from an address other than the relay must not reach the client."""
    if stage == 'datagram':
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as other:
            other.sendto(b'not from the relay', association.source)


def exchange(peer, probe, target='127.0.0.1', period=40, environment=None):
    """A few rounds through one association, with equal bytes at both ends and nothing after Off."""
    with peer, Probe(probe, env=environment) as client:
        def complete():
            sent = sum(association.sent + association.replied for association in peer.associations)
            return len(client.sends) >= 5 and client.received == sent

        client.ask(client.server(peer), f'on {period} {target}')
        client.until(complete)
        client.ask('off')
        association, = peer.associations
        client.until(lambda: association.ended)
        client.wait(0.1)
        assert [host for _, host in association.datagrams] == [target] * len(client.sends)
        assert client.count == len(client.sends)
        size = len(client.sends) * (23 if ':' in target else 11)
        assert sum(count for _, count in client.io if count > 0) == association.received + size
        assert not association.rest
        assert not client.other_texts, client.other_texts


def exchanges(probe):
    ipv6 = socket.AF_INET6
    wildcard = {kind: lambda answer, kind=kind, size=size: b'\5\0\0' + kind + bytes(size) + answer[-2:]
                for kind, size in ((b'\1', 4), (b'\4', 16))}
    return {
        'exchange IPv4': lambda: exchange(Peer(), probe),
        'exchange IPv6': lambda: exchange(Peer(ipv6), probe, '::1'),
        'exchange IPv4 server, IPv6 target': lambda: exchange(Peer(), probe, '::1'),
        'exchange IPv6 server, IPv4 target': lambda: exchange(Peer(ipv6), probe),
        'exchange without replies': lambda: exchange(Peer(replies=silent), probe),
        'exchange with credentials': lambda: exchange(Peer(credentials=USER), probe),
        'exchange with the longest credentials': lambda: exchange(Peer(credentials=LONGEST), probe),
        'exchange with a named relay': lambda: exchange(Peer(associate=named(b'localhost')), probe),
        # Not every system knows localhost as an IPv6 name.
        'exchange with a named IPv6 relay': lambda: exchange(Peer(ipv6, associate=named(b'::1')), probe),
        'exchange with relay 0.0.0.0': lambda: exchange(Peer(associate=wildcard[b'\1']), probe),
        'exchange with relay ::': lambda: exchange(Peer(associate=wildcard[b'\4']), probe),
        'exchange with a burst of useless replies': lambda: exchange(Peer(replies=burst), probe, period=300),
        'exchange beside a stranger': lambda: exchange(Peer(at=stranger), probe),
    }


def refused(text, peer, probe):
    """The setup ends with a clear text and without a datagram."""
    with peer, Probe(probe) as client:
        client.ask(client.server(peer), 'on 40 127.0.0.1')
        client.until(lambda: client.text == text)
        assert not client.sends and not peer.datagrams


def unexpected_data(probe):
    with Peer(associate=lambda answer: answer + b'x') as peer, Probe(probe) as client:
        client.ask(client.server(peer), 'on 40 127.0.0.1')
        client.until(lambda: client.text == 'Unexpected data on SOCKS5 UDP control connection.')


def setup_timeout(probe):
    with Peer(at=lambda stage, _: time.sleep(6)) as peer, Probe(probe) as client:
        client.ask(client.server(peer), 'on 40 127.0.0.1')
        client.until(lambda: client.text == 'SOCKS5 connection setup timed out.')
        assert 4.9 < client.states[-1][0] - client.states[-2][0] < 5.5 and not client.sends


def refusals(probe):
    other_family = b'\5\0\0\4' + socket.inet_pton(socket.AF_INET6, '::1') + struct.pack('!H', 9)
    rejected = 'SOCKS5 UDP ASSOCIATE was rejected.'
    cases = {
        'refused method': ('SOCKS5 authentication method was rejected.', dict(method=b'\5\xff')),
        'refused credentials': ('SOCKS5 authentication failed.', dict(credentials=USER, status=b'\1\1')),
        'refused version': (rejected, dict(associate=lambda a: b'\4' + a[1:])),
        'refused request': (rejected, dict(associate=lambda a: b'\5\7' + a[2:])),
        'refused reserved byte': (rejected, dict(associate=lambda a: a[:2] + b'\1' + a[3:])),
        'refused address type': ('Unsupported SOCKS5 relay address type.',
                                 dict(associate=lambda a: a[:3] + b'\2' + a[4:])),
        'refused port zero': ('SOCKS5 relay returned port zero.', dict(associate=lambda a: a[:-2] + b'\0\0')),
        'refused relay of the other family':
            ('Unsupported SOCKS5 relay: its IP family differs from the server connection.',
             dict(associate=lambda a: other_family)),
        'refused by closing': ('SOCKS5 control connection closed.', dict(at=lambda stage, _: False)),
    }
    tests = {name: lambda text=text, options=options: refused(text, Peer(**options), probe)
             for name, (text, options) in cases.items()}
    tests['refused unexpected data'] = lambda: unexpected_data(probe)
    tests['refused by not answering'] = lambda: setup_timeout(probe)
    return tests


def every_step(probe, command, check):
    """The command arrives at each step of a setup and one round, up to the last reply.

    The steps are the server's address, the statistics and each socket call. While the command is
    accepted the service is held there. The check gets the bytes of all later socket calls.
    """
    for step in range(1, 15):
        with Peer(credentials=USER, whole=True) as peer, Probe(probe) as client:
            client.ask(f'stop-at {step}', client.server(peer), 'on 60000 127.0.0.1,127.0.0.2')
            if step == 14:
                client.until(lambda: len(peer.datagrams) == 2)
                client.wait(0.1)
                assert len(client.steps) + len(client.io) == 13, client.io
                return
            assert client.ask('stopped')['stopped'], ('step', step)
            client.ask(command)
            before = len(client.io)
            client.ask('resume')
            check(client, peer, lambda: [count for _, count in client.io[before:]])


def end_at_every_step(probe, command, text):
    def nothing_follows(client, peer, later):
        client.until(lambda: client.text == text and all(association.ended for association in peer.associations))
        client.wait(0.1)
        assert not [count for count in later() if count > 0], later()
        assert not any(association.rest for association in peer.associations)
        assert len(peer.datagrams) == len(client.sends)
    every_step(probe, command, nothing_follows)


def edit_at_every_step(probe):
    """Destinations and a period that were replaced are not used again; the connection is."""
    def only_the_new_ones_follow(client, peer, later):
        client.until(lambda: later().count(11) >= 4 and len(peer.datagrams) >= len(client.sends))
        replaced = len(client.sends) - later().count(11)
        hosts = [host for _, host in peer.datagrams[replaced:]][:4]
        assert hosts == ['127.0.0.3', '127.0.0.4'] * 2 and client.connections == 1, (hosts, client.connections)
        on_time([client.sends[replaced + 2] - client.sends[replaced]], [0.3])
    every_step(probe, 'on 300 127.0.0.3,127.0.0.4', only_the_new_ones_follow)


def off_while_parsing(probe):
    many = ','.join(f'10.{i >> 8}.{i & 255}.1' for i in range(65_536))
    with Peer() as peer, Probe(probe) as client:
        client.ask(client.server(peer), 'on 1000 ' + many)
        time.sleep(0.02)
        ended = client.ask('off')['done'] / 1e9
        client.wait(0.5)
        later = [at for at in [*client.steps, *(at for at, _ in client.io)] if at > ended]
        assert client.text == 'Off' and not later, later


def faults(probe, library, directory):
    """Interrupted, partial, refused and dropped socket calls, injected on Linux only."""
    def environment(**values):
        return {**os.environ, 'LD_PRELOAD': str(library), **values}

    def drops():
        # The second and third datagram of the connection are dropped by the system.
        with Peer(replies=silent) as peer, Probe(probe, env=environment(UDP_ECHO_DROP='2')) as client:
            client.ask(client.server(peer), 'on 80 127.0.0.1')
            client.until(lambda: client.count >= 3)
            texts = [text for _, text, _ in client.states]
            error = 'UDP send error 90; continuing at the configured period'
            assert texts.count(error) == 1 and texts.index(error) < len(texts) - 1 and texts[-1] == 'Sending UDP Echo'
            client.ask('off')
            client.until(lambda: client.text == 'Off' and len(peer.datagrams) == len(client.sends))
            assert client.count == len(client.sends) and client.connections == 1

    def off_during_calls():
        """Off waits for a call that has passed its check. No later one enters the system."""
        starts = directory / 'late-calls'
        starts.write_bytes(b'')
        with Peer(credentials=USER) as peer, Probe(probe, env=environment(UDP_ECHO_LATE=str(starts))) as client:
            client.ask(client.server(peer))
            for turn in range(40):
                client.ask('on 5 127.0.0.1,127.0.0.2')
                time.sleep(turn * 0.003)        # From the first connect() to the rounds.
                ended = client.ask('off')['done'] / 1e9
                time.sleep(0.03)
                last = max(map(float, starts.read_text().split()), default=0)
                assert last <= ended, ('a call after Off', last - ended)
            assert client.sends

    def lookup(name, relay, during, other, further=0):
        """Each lookup writes one byte to a file and waits for its lock. Two are wanted, one after the other.

        The server that replaces the first one during the lookup can need further ones.
        Returns the datagrams after the first lookup and the number of connections.
        """
        lookups = directory / name
        with open(lookups, 'wb') as lock, Peer(associate=named(relay)) as peer, other, \
                Probe(probe, env=environment(UDP_ECHO_LOOKUPS=str(lookups))) as client:
            fcntl.flock(lock, fcntl.LOCK_EX)
            client.ask(client.server(peer), 'on 200 127.0.0.1,::1')
            client.until(lambda: lookups.read_bytes() and client.received == 2 * (9 + len(relay)))
            during(client, other)
            released = time.monotonic()
            fcntl.flock(lock, fcntl.LOCK_UN)
            client.wait(0.5)
            assert lookups.read_bytes() == b'.' * (1 + further) and not peer.datagrams, lookups.read_bytes()
            assert all(association.ended for association in peer.associations)
            assert 'SOCKS5' not in client.text, client.text
            return sum(at > released for at in client.sends), client.connections

    def off_during_lookup():
        assert lookup('lookups-off', b'localhost', lambda client, _: client.ask('off'), Peer()) == (0, 2)

    def new_server_during_lookup(name, relay):
        def change(client, other):
            client.ask(client.server(other))
            client.until(lambda: len(client.sends) >= 4)
        sent, connections = lookup(name, relay, change, Peer())
        assert sent >= 2 and connections == 4, (sent, connections)

    def named_new_server_during_lookup():
        """Both associations with the new server get the address of its relay."""
        def change(client, other):
            before = client.received
            client.ask(client.server(other))
            client.until(lambda: client.received == 2 * before)

        other = Peer(associate=named(b'localhost'))
        lookup('lookups-both', b'localhost', change, other, further=2)
        assert {host for _, host in other.datagrams} == {'127.0.0.1', '::1'}, other.datagrams

    return {
        'faulty socket calls': lambda: exchange(Peer(credentials=LONGEST), probe,
                                                environment=environment(UDP_ECHO_FAULTS='1')),
        'dropped datagrams': drops,
        'Off during a call': off_during_calls,
        'Off during a lookup': off_during_lookup,
        'new server during a lookup': lambda: new_server_during_lookup('lookups-server', b'localhost'),
        # An IPv4 relay with an IPv6 address as its name cannot be found.
        'new server during a failing lookup': lambda: new_server_during_lookup('lookups-failing', b'::1'),
        'named new server during a lookup': named_new_server_during_lookup,
    }


def tests(build):
    probe = build.probe
    found = {**exchanges(probe), **refusals(probe),
             'Off at every step': lambda: end_at_every_step(probe, 'off', 'Off'),
             'server end at every step': lambda: end_at_every_step(probe, 'no-server', 'Waiting for SOCKS5 server'),
             'edit at every step': lambda: edit_at_every_step(probe),
             'Off while parsing': lambda: off_while_parsing(probe)}
    if sys.platform == 'linux':
        found.update(faults(probe, build.faults, build.out))
    return found
