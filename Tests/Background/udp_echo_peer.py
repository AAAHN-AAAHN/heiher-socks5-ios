"""Independent SOCKS5 server and the driver of UDPEchoProbe.swift for the UDP Echo tests."""
import json
import math
import sys
import os
import select
import signal
import socket
import struct
import subprocess
import threading
import time


def addresses(count):
    """That many IPv4 loopback addresses."""
    return [f'127.{1 + (i >> 16)}.{i >> 8 & 255}.{i & 255}' for i in range(count)]


def silent(_):
    """Replies of a peer that never answers."""
    return []


def exactly(connection, count):
    data = b''
    while len(data) < count:
        part = connection.recv(count - len(data))
        if not part:
            raise EOFError
        data += part
    return data


def address(kind, data):
    family, size = (socket.AF_INET, 4) if kind == 1 else (socket.AF_INET6, 16)
    assert kind in (1, 4), ('address type', kind)
    return socket.inet_ntop(family, data[:size])


def end(connection):
    try:
        connection.shutdown(socket.SHUT_RDWR)
        return time.monotonic()
    except OSError:
        return None        # The other end was faster.



def wait_readable(readers, timeout):
    if timeout is None or sys.platform != 'darwin':
        return select.select(readers, [], [], timeout)[0]
    queue = select.kqueue()
    try:
        events = [select.kevent(sock.fileno(), filter=select.KQ_FILTER_READ,
                               flags=select.KQ_EV_ADD | select.KQ_EV_ENABLE) for sock in readers]
        events.append(select.kevent(0, filter=select.KQ_FILTER_TIMER,
                                    flags=select.KQ_EV_ADD | select.KQ_EV_ONESHOT,
                                    fflags=getattr(select, 'KQ_NOTE_NSECONDS', 0x4) |
                                           getattr(select, 'KQ_NOTE_CRITICAL', 0x20),
                                    data=max(1, math.ceil(timeout * 1e9))))
        observed = queue.control(events, len(events), None)
        for event in observed:
            if event.flags & select.KQ_EV_ERROR:
                raise OSError(event.data, 'kevent fixture wait')
        ready = {event.ident for event in observed if event.filter == select.KQ_FILTER_READ}
        return [sock for sock in readers if sock.fileno() in ready]
    finally:
        queue.close()


class Association:
    """What one control connection and its UDP relay received and sent."""

    def __init__(self, index):
        self.index = index
        self.accepted = time.monotonic()
        self.credentials = None
        self.source = None      # Address and port the client announced for its datagrams.
        self.datagrams = []     # Arrival time and destination address.
        self.received = self.sent = self.replied = 0    # Control bytes and reply bytes.
        self.rest = b''         # Control bytes after the complete request.
        self.idle_closed = None  # Successful idle-triggered control shutdown, before fixture teardown.
        self.ended = None


class Peer:
    """A SOCKS5 server on loopback, written from RFC 1928 and RFC 1929 without code of the app.

    The arguments replace an answer or limit the service:
    credentials  required user name and password
    whole  sends each control answer in one piece instead of byte by byte
    method, status  bytes answered to the greeting and to the credentials
    associate  function that changes the answer to the UDP request
    replies  function from a datagram to the datagrams sent back, an echo by default
    idle  seconds without a datagram after which an association ends
    at  function called with the stage and the association before each answer; False ends the connection
    """

    def __init__(self, family=socket.AF_INET, *, credentials=None, whole=False, method=None, status=b'\1\0',
                 associate=lambda answer: answer, replies=lambda packet: [packet], idle=None,
                 at=lambda stage, association: True):
        self.host = '127.0.0.1' if family == socket.AF_INET else '::1'
        self.listener = socket.create_server((self.host, 0), family=family)
        # Connections take this over. macOS refuses it for one whose client is gone.
        self.listener.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        self.port = self.listener.getsockname()[1]
        self.family, self.credentials, self.whole = family, credentials, whole
        self.method, self.status = method, status
        self.associate, self.replies, self.idle, self.at = associate, replies, idle, at
        self.associations, self.connections, self.errors = [], [], []
        self.threads = [threading.Thread(target=self.accept)]
        self.threads[0].start()

    def accept(self):
        while True:
            try:
                connection, client = self.listener.accept()
            except OSError:
                return
            association = Association(len(self.associations))
            self.associations.append(association)
            self.connections.append(connection)
            thread = threading.Thread(target=self.serve, args=(connection, client, association))
            self.threads.append(thread)
            thread.start()

    def serve(self, connection, client, association):
        with connection, socket.socket(self.family, socket.SOCK_DGRAM) as relay:
            try:
                connection.settimeout(20)
                relay.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 512 << 10)    # As the app's server does.
                relay.bind((self.host, 0))
                self.negotiate(connection, client, association, relay.getsockname()[1]) and \
                    self.relay(connection, association, relay)
                # A client that was told to stop must not send anything more.
                while data := connection.recv(4096):
                    association.rest += data
            except (EOFError, ConnectionError):
                pass
            except Exception as error:
                self.errors.append(repr(error))
            association.ended = time.monotonic()

    def answer(self, connection, association, stage, data):
        if self.at(stage, association) is False:
            end(connection)
            return False
        for part in [data] if self.whole else [data[i:i + 1] for i in range(len(data))]:
            connection.sendall(part)
            association.sent += len(part)
        return True

    def negotiate(self, connection, client, association, relay_port):
        def read(count):
            data = exactly(connection, count)
            association.received += count
            return data

        method = 2 if self.credentials else 0
        assert read(3) == bytes([5, 1, method]), 'greeting'
        if not self.answer(connection, association, 'greeting', self.method or bytes([5, method])):
            return False
        if self.credentials:
            assert read(1) == b'\1', 'authentication version'
            association.credentials = tuple(read(read(1)[0]).decode() for _ in range(2))
            assert association.credentials == self.credentials, association.credentials
            if not self.answer(connection, association, 'credentials', self.status):
                return False
        version, command, reserved, kind = read(4)
        assert (version, command, reserved) == (5, 3, 0), 'UDP request'
        source = address(kind, read(4 if kind == 1 else 16))
        association.source = source, struct.unpack('!H', read(2))[0]
        assert source == client[0] and association.source[1], association.source
        kind = 1 if self.family == socket.AF_INET else 4
        answer = b'\5\0\0' + bytes([kind]) + socket.inet_pton(self.family, self.host) + struct.pack('!H', relay_port)
        return self.answer(connection, association, 'associate', self.associate(answer))

    def relay(self, connection, association, relay):
        used = time.monotonic()
        while True:
            left = None if self.idle is None else used + self.idle - time.monotonic()
            if left is not None and left <= 0:
                association.idle_closed = end(connection)
                return
            ready = wait_readable([relay, connection], left)
            if not ready:
                continue
            if relay not in ready:
                return      # Only once every datagram has been read.
            packet, source = relay.recvfrom(65_535)
            used = time.monotonic()
            assert source[:2] == association.source, source
            assert packet[:3] == b'\0\0\0', packet
            size = 4 if packet[3] == 1 else 16
            assert packet[4 + size:] == b'\0\7\0', 'UDP port 7 and one zero byte'
            association.datagrams.append((used, address(packet[3], packet[4:])))
            if self.at('datagram', association) is False:
                end(connection)
                return
            for reply in self.replies(packet):
                relay.sendto(reply, source)
                association.replied += len(reply)

    def end_associations(self):
        for connection in list(self.connections):
            end(connection)

    @property
    def datagrams(self):
        return [datagram for association in self.associations for datagram in association.datagrams]

    def close(self):
        end(self.listener)      # Wakes accept() on Linux, where close() does not.
        self.listener.close()
        # Wait for accept to leave before taking the connection list: no connection can
        # be appended after the shutdown sweep.
        self.threads[0].join(25)
        assert not self.threads[0].is_alive(), 'the peer still accepts'
        self.end_associations()
        for thread in self.threads[1:]:
            thread.join(25)
            assert not thread.is_alive(), 'the peer still runs'
        assert not self.errors, self.errors

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close()


class Probe:
    """One process with the production service. Times are its monotonic clock in seconds.

    The option 'no-record' leaves out the socket calls, 'no-statistics' keeps the statistics unready and
    'sockets' counts the open sockets.
    """

    def __init__(self, executable, *option, env=None):
        self.process = subprocess.Popen([str(executable), *option], stdin=subprocess.PIPE,
                                        stdout=subprocess.PIPE, env=env)
        self.unread = b''
        self.io = []        # Time and bytes of each socket call: sent, or received as a negative number.
        self.sends = []     # Times of the Echo datagrams; no control message of these tests has their size.
        self.steps = []     # Times at which the service asked for the server or for statistics.
        self.states = []    # Time, text and count of each publication.

    def ask(self, *commands):
        """Hands over all commands at once and returns the time at which the last one was done."""
        self.process.stdin.write(''.join(command + '\n' for command in commands).encode())
        self.process.stdin.flush()
        for command in commands:
            deadline = time.monotonic() + 20
            while b'\n' not in self.unread:
                remaining = deadline - time.monotonic()
                ready = remaining > 0 and select.select([self.process.stdout], [], [], remaining)[0]
                data = os.read(self.process.stdout.fileno(), 1 << 20) if ready else b''
                assert data, (command[:80], 'no answer', self.process.poll())
                self.unread += data
            line, _, self.unread = self.unread.partition(b'\n')
            answer = json.loads(line)
            io = [(at / 1e9, count) for at, count in zip(answer['at'], answer['bytes'])]
            self.io += io
            self.sends += [at for at, count in io if count in (11, 23)]
            self.steps += [at / 1e9 for at in answer['steps']]
            self.states += [(state['at'] / 1e9, state['text'], state['count']) for state in answer['states']]
        return answer

    def server(self, peer):
        return f'server {peer.host} {peer.port}' + ''.join(' ' + part for part in peer.credentials or ())

    def until(self, condition, limit=10, pause=0.01):
        deadline = time.monotonic() + limit
        while True:
            self.ask('take')
            if condition():
                return
            assert time.monotonic() < deadline, ('not reached', self.states[-3:], len(self.sends))
            time.sleep(pause)

    def wait(self, seconds):
        time.sleep(seconds)
        self.ask('take')

    def suspend(self, seconds):
        """Stops the whole process for a while, as iOS does with an app in the background, and returns the end."""
        self.process.send_signal(signal.SIGSTOP)
        try:
            time.sleep(seconds)
        finally:
            self.process.send_signal(signal.SIGCONT)
        return time.monotonic()

    @property
    def text(self):
        return self.states[-1][1] if self.states else ''

    @property
    def other_texts(self):
        """States that do not belong to a service that works."""
        return {text for _, text, _ in self.states} - {
            'Off', 'Connecting to SOCKS5 server', 'UDP Echo ready', 'Sending UDP Echo'}

    @property
    def count(self):
        return self.states[-1][2] if self.states else 0

    @property
    def received(self):
        """Bytes that the service has received."""
        return -sum(count for _, count in self.io if count < 0)

    @property
    def connections(self):
        """Every connection begins with a greeting of three bytes."""
        return sum(count == 3 for _, count in self.io)

    def close(self):
        self.process.stdin.close()
        try:
            status = self.process.wait(10)
        except subprocess.TimeoutExpired:
            self.process.kill()
            status = self.process.wait()
        self.process.stdout.close()
        assert status == 0, ('the probe ended with', status)

    def __enter__(self):
        return self

    def __exit__(self, kind, *_):
        try:
            self.close()
        except AssertionError:
            if kind is None:
                raise
