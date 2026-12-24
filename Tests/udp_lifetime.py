"""How long an association lives, what it costs while idle and what its end must not lose."""
import concurrent.futures
import contextlib
import socket
import sys
import time

from udp_client import (LIMIT, PLAIN, QUIET, Server, accepted, arrival, datagram, encode, ended, exact, expect,
                        finish, frame, framed_answer, pattern, roundtrip)

HOST = '127.0.0.1'
UDP, FRAMES = 3, 5  # The commands UDP ASSOCIATE and UDP in TCP.


def idle_end(control, started, seconds):
    """The association ends when nothing has happened for this time. The last event was after the start."""
    assert ended(control, seconds + LIMIT) is not None, 'The association does not end'
    passed = time.monotonic() - started
    assert passed > seconds - .1, f'The association ended after {passed:.1f} instead of {seconds} seconds'


def unused(server, command):
    """Without any datagram an association costs nothing and ends after udp-new-timeout."""
    started = time.monotonic()
    with socket.create_connection((HOST, server.port), 5) as control:
        accepted(control, command, encode('0.0.0.0', 0))
        before = server.cpu()
        time.sleep(1)
        used = server.cpu() - before
        assert used < .1, f'{used:.2f} s of CPU time in one idle second'
        idle_end(control, started, 2)


def unanswered(server):
    """Requests keep an association alive. It ends udp-new-timeout after the last one."""
    with datagram(HOST) as destination, server.associate() as (control, udp):
        for _ in range(4):
            started = time.monotonic()
            udp.send(PLAIN + encode(*destination.getsockname()) + b'request')
            assert ended(control, 1) is None, 'The association ended too early'
        idle_end(control, started, 3)
        expect(destination, [b'request'] * 4, 'Requests')


def default_lifetime(server):
    """An association without answers keeps one minute with the default configuration."""
    with datagram(HOST) as destination, server.associate() as (control, udp):
        started = time.monotonic()
        udp.send(PLAIN + encode(*destination.getsockname()) + b'request')
        idle_end(control, started, 60)


def last_datagram(server, command, used, size):
    """A datagram that arrived before the control connection closed is still delivered."""
    payload = pattern(size)
    with datagram(HOST) as destination, contextlib.ExitStack() as stack:
        address = encode(*destination.getsockname())
        if command == UDP:
            control, sender = stack.enter_context(server.associate())
            data = PLAIN + address + payload
        else:
            control = sender = stack.enter_context(socket.create_connection((HOST, server.port), 5))
            accepted(control, command, encode('0.0.0.0', 0))
            data = frame(address, payload)
        if used:
            sender.sendall(data)
            expect(destination, [payload], 'First datagram')
        with server.stopped():
            sender.sendall(data)
            control.close()
        expect(destination, [payload], 'Last datagram')


def finished_client(server):
    """A client of UDP in TCP that has finished sending still gets its answers. Then the idle time counts."""
    payloads = [pattern(size, 7) for size in (5, 0, 2048, 48001, 1)]
    with datagram(HOST) as destination, socket.create_connection((HOST, server.port), 5) as control:
        accepted(control, FRAMES, encode('0.0.0.0', 0))
        for payload in payloads:
            control.sendall(frame(encode(*destination.getsockname()), payload))
        control.shutdown(socket.SHUT_WR)
        requests = [arrival(destination, f'A frame of {len(payload)} bytes') for payload in payloads]
        time.sleep(.2)
        started = time.monotonic()
        for payload, relay in requests:
            destination.sendto(payload, relay)
        for payload in payloads:
            framed_answer(control, destination, payload)
        idle_end(control, started, 2)


def unfinished_frame(server):
    """A client that stops inside a frame for too long loses its association. The frames before it arrive, no others."""
    with datagram(HOST) as destination, contextlib.ExitStack() as stack:
        data = frame(encode(*destination.getsockname()), b'request')
        controls = []
        for size in (1, 5):  # The first byte, and the part with both lengths.
            control = stack.enter_context(socket.create_connection((HOST, server.port), 5))
            accepted(control, FRAMES, encode('0.0.0.0', 0))
            control.sendall(data)
            _, relay = arrival(destination, 'The request')
            control.sendall(data * 3 + data[:size])
            controls.append((control, relay))
        time.sleep(QUIET)  # The server waits for the rest of the frames now, and the answers for the server.
        for control, relay in controls:
            destination.sendto(b'answer', relay)
        for control, _ in controls:
            framed_answer(control, destination, b'answer')
            with contextlib.suppress(OSError):  # The server may have closed it already.
                control.sendall(data)
        for control, _ in controls:
            assert ended(control, LIMIT) is not None, 'The association goes on'
        expect(destination, [b'request'] * 6, 'Three frames before each unfinished one')


def closed(sock):
    """The connected UDP socket loses its peer."""
    sock.settimeout(QUIET)
    limit = time.monotonic() + LIMIT
    while time.monotonic() < limit:
        try:
            sock.send(b'late')
            sock.recv(1)
        except ConnectionRefusedError:
            return True
        except socket.timeout:
            pass
    return False


def closed_control(server, command):
    """An association ends with its control connection, all of its sockets are closed."""
    with datagram(HOST) as destination, contextlib.ExitStack() as stack:
        address = encode(*destination.getsockname())
        if command == UDP:
            control, udp = stack.enter_context(server.associate())
            relay = roundtrip(udp, destination, b'before')
            finish(control)
            assert closed(udp), 'The relay socket is still open'
        else:
            control = stack.enter_context(socket.create_connection((HOST, server.port), 5))
            accepted(control, command, encode('0.0.0.0', 0))
            control.sendall(frame(address, b'before'))
            _, relay = arrival(destination, 'The request')
            control.close()  # The client may only have finished sending, until an answer cannot be delivered.
        destination.connect(relay)
        assert closed(destination), 'The destination socket is still open'


def bind_failure(server):
    """An association that cannot bind its destination socket ends at once. The server goes on."""
    with datagram(HOST) as destination:
        for _ in range(3):
            with server.associate() as (control, udp):
                udp.send(PLAIN + encode(*destination.getsockname()) + b'lost')
                assert ended(control, LIMIT) is not None, 'The association goes on'


def silent_address(stack):
    """A loopback address that ignores connections."""
    if sys.platform == 'darwin':
        return '127.0.0.2', 9  # Not configured, and packets to it are dropped.
    busy = stack.enter_context(socket.socket())
    busy.bind((HOST, 0))
    busy.listen(1)
    for _ in range(8):  # The kernel ignores connections beyond a full queue.
        client = stack.enter_context(socket.socket())
        client.setblocking(False)
        client.connect_ex(busy.getsockname())
    return busy.getsockname()


def unanswered_connect(server):
    """A CONNECT to a host that does not answer ends with the reply "host unreachable"."""
    with contextlib.ExitStack() as stack:
        address = encode(*silent_address(stack))
        control = stack.enter_context(socket.create_connection((HOST, server.port), 5))
        started = time.monotonic()
        control.sendall(b'\5\1\0' + b'\5\1\0' + address)
        assert exact(control, 2) == b'\5\0', 'The greeting was refused'
        reply = exact(control, 4)
        assert reply[:2] == b'\5\4', f'REP {reply[1]} instead of 4'
        assert time.monotonic() - started > .9, 'The reply does not come from connect-timeout'


def tests(binary, out):
    """Name and action of every test. The one that takes a minute runs beside the others."""
    def with_server(action, *arguments, main=None, **misc):
        options = {key.replace('_', '-'): value for key, value in misc.items()}
        with Server(binary, out, main={'workers': 1, **(main or {})}, misc=options) as server:
            action(server, *arguments)

    pool = concurrent.futures.ThreadPoolExecutor(1)
    minute = pool.submit(with_server, default_lifetime)
    names = {UDP: 'UDP', FRAMES: 'UDP in TCP'}
    # The first option is the same for engines that do not know the second one.
    for command in names:
        yield (f'unused {names[command]}', lambda command=command: with_server(
            unused, command, udp_read_write_timeout=2000, udp_new_timeout=2000))
    yield 'unanswered', lambda: with_server(unanswered, udp_read_write_timeout=60000, udp_new_timeout=3000)
    for command in names:
        for used in (False, True):
            for size in (5, 48001):
                yield (f'last datagram {names[command]} {"running" if used else "new"} {size}',
                       lambda arguments=(command, used, size): with_server(last_datagram, *arguments))
        yield f'closed control {names[command]}', lambda command=command: with_server(closed_control, command)
    for action in finished_client, unfinished_frame:
        yield action.__name__.replace('_', ' '), lambda action=action: with_server(
            action, udp_read_write_timeout=2000, udp_new_timeout=2000)
    yield 'bind failure', lambda: with_server(bind_failure, main={'bind-address-v4': '192.0.2.1'})
    yield 'unanswered CONNECT', lambda: with_server(unanswered_connect, connect_timeout=1000)
    yield 'default lifetime', minute.result
