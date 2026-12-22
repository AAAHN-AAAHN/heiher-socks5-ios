"""UDP through a real server: payloads, addresses, headers, peers and errors on loopback."""
import concurrent.futures
import contextlib
import errno
import select
import socket
import struct
import time

from udp_client import (PLAIN, Server, answer, datagram, decode, encode, ended, exact, extra, largest,
                        pattern, receive, request, roundtrip)

IPV4, IPV6 = HOSTS = '127.0.0.1', '::1'
PREFIXES = [b'\0\0\1', b'\0\0\x82', b'\0\0\xff', b'\1\0\0', b'\0\1\0', b'\xff\xff\xff']


def payloads(server, host, name=False, **client):
    """Every size in both directions, alone and queued behind others."""
    with datagram(host) as destination, server.associate(host, **client) as (_, udp):
        for size in (0, 1, 64, 512, 1200, 1400, 1477, 1478, 1479, 1489, 1490, 1491, 1499, 1500, 1501, 1999,
                     2000, 2001, 2048, 4096, 30001, 48000, 48001, largest(host, name), 1):
            relay = roundtrip(udp, destination, pattern(size), pattern(min(size, largest(host))), name)
        for size in (0, 1, 1500, 1501, 2048, 48001, largest(host), 1):
            roundtrip(udp, destination, b'small', pattern(size, 3), name)
        endpoint = destination.getsockname()[:2]
        for sizes in ((7, 2048, 19, 48001, 0, 4096, 1), [128] * 24):
            queue = [pattern(size, salt) for salt, size in enumerate(sizes)]
            with server.stopped():
                for payload in queue:
                    udp.send(PLAIN + encode(*endpoint, name) + payload)
            assert sorted(receive(destination, len(queue))) == sorted(queue), 'Queued requests changed'
            with server.stopped():
                for payload in queue:
                    destination.sendto(payload, relay)
            answers = [PLAIN + encode(*endpoint) + payload for payload in queue]
            assert sorted(receive(udp, len(queue))) == sorted(answers), 'Queued answers changed'


def frames(server, host, name=False):
    """UDP in TCP keeps the size of every datagram, also when its header arrives in parts."""
    with datagram(host) as destination, socket.create_connection((host, server.port), 5) as control:
        assert request(control, 5, encode('::' if ':' in host else '0.0.0.0', 0))[0] == 0
        address = encode(*destination.getsockname()[:2], name)
        for size in (0, 1, 1493, 1500, 1501, 2048, 4096, 30001, 48001, 65507 if host == IPV4 else 65527, 1):
            payload = pattern(size, 11)
            frame = struct.pack('!HB', size, 3 + len(address)) + address + payload
            for part in frame[:2], frame[2:5], frame[5:]:
                control.sendall(part)
            received, relay = destination.recvfrom(70000)
            assert received == payload, f'A frame of {size} bytes arrived as {len(received)} other ones'
            destination.sendto(payload, relay)
            length, header = struct.unpack('!HB', exact(control, 3))
            source, _ = decode(exact(control, header - 3))
            assert (length, source) == (size, destination.getsockname()[:2]), 'Wrong frame header'
            assert exact(control, length) == payload, 'Changed answer'


def bad_frames(server):
    """A malformed or incomplete frame reaches nobody and ends the connection."""
    with datagram(IPV4) as destination:
        address = encode(*destination.getsockname())
        for frame in (b'\0\x08', struct.pack('!HB', 4, 9) + address + b'data', b'\0\1\5\x7f\0x',
                      struct.pack('!HB', 2048, 10) + address + b'short'):
            with socket.create_connection((IPV4, server.port), 5) as control:
                assert request(control, 5, encode('0.0.0.0', 0))[0] == 0
                control.sendall(frame)
                try:
                    control.shutdown(socket.SHUT_WR)
                except OSError as error:  # The server may already have closed it.
                    assert error.errno in (errno.ENOTCONN, errno.ECONNRESET, errno.EPIPE)
                assert ended(control, 5) is not None, f'The connection stays open after {frame[:16]}'
                assert not extra(destination), f'A datagram came out of {frame[:16]}'


def first_peer(server, host):
    """A datagram without a usable header does not decide which port belongs to the client."""
    with datagram(host) as destination:
        address = encode(*destination.getsockname()[:2])
        port = address[-2:]
        bad = [prefix + address + b'x' for prefix in PREFIXES]
        bad += [b'', b'\0', PLAIN, PLAIN + address[:-1], b'\0\0\1' + address[:-1], PLAIN + b'\5' + address[1:],
                PLAIN + b'\3\0' + port + b'x', PLAIN + b'\3\2::' + port[:1], PLAIN + b'\3\4::1\0' + port + b'x']
        for data in bad:
            with server.associate(host) as (_, udp), datagram(host) as other:
                other.connect(udp.getpeername())
                other.send(data)
                assert not extra(destination), f'{data[:24]} was forwarded'
                for payload in (b'first', b'', pattern(2048)):
                    roundtrip(udp, destination, payload)


def dropped(server, host, name=False, **client):
    """Bad datagrams disappear one by one from a queue with good ones."""
    with datagram(host) as destination, server.associate(host, **client) as (_, udp):
        endpoint = destination.getsockname()[:2]
        address = encode(*endpoint, name)
        roundtrip(udp, destination, b'first', name=name)
        bad = [prefix + address for prefix in PREFIXES] + [PLAIN + b'\3\0' + address[-2:]]
        with server.stopped():
            for size in (0, 7, 2048):
                for header in bad:
                    udp.send(header + pattern(size))
        assert not extra(destination), 'A bad datagram was forwarded'
        good = [b'one', b'', pattern(2048), b'last']
        with server.stopped():
            for payload in good:
                for header in bad:
                    udp.send(header + b'bad')
                udp.send(PLAIN + address + payload)
        assert sorted(receive(destination, len(good))) == sorted(good), 'Wrong selection'
        roundtrip(udp, destination, b'after', name=name)


def foreign_sender(server, host, foreign):
    """Only the address of the control connection can use an association, and only one of its ports."""
    with datagram(host) as destination, datagram(host) as other, datagram(foreign) as stranger:
        header = PLAIN + encode(*destination.getsockname()[:2])
        with server.associate(host) as (_, udp):
            port = udp.getpeername()[1]
            stranger.sendto(header + b'stranger', (foreign, port))
            assert not extra(destination), 'A foreign address was served'
            roundtrip(udp, destination, b'client')
        with server.associate(host) as (_, udp):
            port = udp.getpeername()[1]
            with server.stopped():
                udp.send(header + b'first')
                for _ in range(12):
                    other.sendto(header + b'other port', (host, port))
                    stranger.sendto(header + b'stranger', (foreign, port))
                udp.send(header + b'last')
            assert receive(destination, 2) == [b'first', b'last'], 'Queued strangers were served'
            roundtrip(udp, destination, b'client')


def families(server, first, second):
    """One association reaches destinations of both address families without a bind address."""
    with datagram(first) as one, datagram(second) as two, server.associate(IPV4) as (_, udp):
        for size in (64, 512, 2048, 1):
            roundtrip(udp, one, pattern(size))
            roundtrip(udp, two, pattern(size, 5))


def closed_destination(server, host):
    """The error of an unreachable destination stays without effect."""
    with datagram(host) as destination, server.associate(host, known=True) as (control, udp):
        with datagram(host) as closed:
            address = encode(*closed.getsockname()[:2])
        roundtrip(udp, destination, b'before')
        for _ in range(3):
            udp.send(PLAIN + address + b'lost')
            time.sleep(.02)
            roundtrip(udp, destination, b'after')
        with server.stopped():
            for _ in range(12):
                udp.send(PLAIN + address + b'lost')
            udp.send(PLAIN + encode(*destination.getsockname()[:2]) + b'queued')
        assert receive(destination, 1) == [b'queued']
        assert not select.select([control], [], [], 0)[0], 'The association ended'


def closed_client(server, host):
    """An answer to a closed client port does not stop later requests or answers."""
    with datagram(host) as destination, server.associate(host, known=True) as (_, udp), \
            contextlib.ExitStack() as sockets:
        relay = roundtrip(udp, destination, b'before')
        port, peer = udp.getsockname()[1], udp.getpeername()
        for _ in range(3):
            udp.close()
            for _ in range(12):
                destination.sendto(b'lost', relay)
            time.sleep(.05)
            udp = sockets.enter_context(datagram(host, port))
            udp.connect(peer)
            roundtrip(udp, destination, b'after')


def oversized_answer(server, known):
    """An answer that does not fit behind its SOCKS5 header is lost alone."""
    with datagram(IPV4) as destination, server.associate(IPV4, known=known) as (_, udp):
        relay = roundtrip(udp, destination, b'first', pattern(largest(IPV4)))
        with server.stopped():
            for payload in (b'before', pattern(65507, 19), b'after', pattern(65507, 23), b''):
                destination.sendto(payload, relay)
        for payload in (b'before', b'after', b''):
            answer(udp, destination, payload)
        assert not extra(udp)
        roundtrip(udp, destination, b'last')


def isolation(server, known):
    """The answers of simultaneous associations go to their clients. One ends, the others go on."""
    with datagram(IPV4) as destination, contextlib.ExitStack() as associations:
        items = [associations.enter_context(server.associate(IPV4, known=known)) for _ in range(3)]
        header = PLAIN + encode(*destination.getsockname())
        for index, (_, udp) in enumerate(items):
            udp.send(header + pattern(64, index))
        for _ in items:
            destination.sendto(*destination.recvfrom(70000))
        for index, (_, udp) in enumerate(items):
            answer(udp, destination, pattern(64, index))
        for used in items[0]:
            used.close()
        time.sleep(.1)
        for _, udp in items[1:]:
            roundtrip(udp, destination, pattern(1200))


def shared_port(server, host):
    """Clients that do not name their port are all accepted on a fixed port. One at a time works."""
    with datagram(host) as destination, contextlib.ExitStack() as associations:
        items = [associations.enter_context(server.associate(host)) for _ in range(3)]
        assert {udp.getpeername()[1] for _, udp in items} == {server.port}, 'Not the fixed port'
        for item in items[:2]:
            for used in item:
                used.close()
        time.sleep(.1)
        roundtrip(items[2][1], destination, b'alone')


def parallel(server):
    """Associations of all kinds at the same time."""
    with concurrent.futures.ThreadPoolExecutor(6) as pool:
        jobs = [pool.submit(payloads, server, host, known=known) for host in HOSTS for known in (False, True)]
        for job in jobs + [pool.submit(frames, server, host) for host in HOSTS]:
            job.result()


def tests(binary, out):
    """Name and action of every test. Each one has its own server."""
    def case(check, *arguments, main=None, fixed=False, **client):
        def action():
            with Server(binary, out, fixed, main) as server:
                check(server, *arguments, **client)

        options = {**client, **(main or {}), **({'fixed': True} if fixed else {})}
        return ' '.join([check.__name__, *arguments, *(f'{key}={value}' for key, value in options.items())]), action

    for host, client in ((IPV4, {'known': True}), (IPV4, {}), (IPV4, {'name': True}),
                         (IPV6, {'known': True}), (IPV6, {}), (IPV6, {'name': True})):
        yield case(payloads, host, **client)
        yield case(dropped, host, **client)
    yield case(payloads, IPV4, hint=IPV6)
    for host in HOSTS:
        yield case(frames, host)
        yield case(frames, host, name=True)
        yield case(first_peer, host)
        yield case(closed_destination, host)
        yield case(closed_client, host)
    yield case(bad_frames)
    for known in (False, True):
        yield case(oversized_answer, known=known)
    for first, second in (HOSTS, HOSTS[::-1]):
        yield case(foreign_sender, first, second, main={'udp-listen-address': '::'})
        yield case(families, first, second, main={'bind-address-v4': ''})
    for workers in (1, 4):
        yield case(isolation, known=False, main={'workers': workers})
        yield case(parallel, main={'workers': workers})
    yield case(payloads, IPV4, known=True, fixed=True)
    yield case(payloads, IPV6, fixed=True)
    yield case(closed_destination, IPV4, fixed=True)
    yield case(isolation, known=True, fixed=True)
    for host in HOSTS:
        yield case(shared_port, host, fixed=True)
