"""The service's rounds, connections and states, seen from its socket calls and from a peer."""
import collections
import functools
import statistics
import threading
import time

from udp_echo_peer import Peer, Probe, addresses, silent

CLOSED = 'SOCKS5 control connection closed.'
BATCH = 512     # Datagrams that the service hands to a relay at once.


class Late(AssertionError):
    """Everything happened, but not at its time. That can be due to the computer, so the test is repeated."""


def on_time(times, expected, tolerance=0.1):
    assert len(times) == len(expected), (times, expected)
    if any(abs(at - due) >= tolerance for at, due in zip(times, expected)):
        raise Late(times, expected)


def gaps(times):
    return [after - before for before, after in zip(times, times[1:])]


def groups(sends):
    """Start and size of each run of datagrams without a pause."""
    found = []
    for at, before in zip(sends, [float('-inf'), *sends]):
        if at - before > 0.1:
            found.append([at - sends[0], 0])
        found[-1][1] += 1
    return found


def cadence(probe):
    with Peer() as peer, Probe(probe) as client:
        client.ask(client.server(peer), 'on 100 127.0.0.1')
        client.until(lambda: len(client.sends) > 20)
        assert abs(statistics.median(gaps(client.sends)) - 0.1) < 0.005, gaps(client.sends)
        # The address of the server and the statistics are asked for once, not per round.
        assert len(client.steps) == 2 and client.connections == 1


def lost_connection(probe):
    """The rounds that pass without a connection are skipped; the others keep their time."""
    with Peer() as peer, Probe(probe) as client:
        client.ask(client.server(peer), 'on 400 127.0.0.1')
        client.until(lambda: len(client.sends) >= 2)
        ended = time.monotonic()
        peer.end_associations()
        client.until(lambda: client.sends[-1] > ended + 1.8)
        # The service connects again after one second, in the middle between two rounds.
        again = peer.associations[1].accepted
        rounds = [client.sends[0] + number * 0.4 for number in range(100)]
        expected = [at for at in rounds if at < ended or again < at < client.sends[-1] + 0.1]
        on_time(client.sends, expected)
        assert CLOSED in [text for _, text, _ in client.states]
        assert client.connections == 2 and client.text == 'Sending UDP Echo'
        # After a connection that worked, the delays start again with one second.
        ended = time.monotonic()
        peer.end_associations()
        client.until(lambda: len(peer.associations) >= 3)
        assert peer.associations[2].accepted - ended < 1.5


def new_server(probe):
    """A server that starts again does not shift the rounds or cause an extra one."""
    with Peer() as first, Peer() as second, Probe(probe) as client:
        client.ask(client.server(first), 'on 700 127.0.0.1')
        client.until(lambda: len(client.sends) >= 2)
        client.wait(0.25)
        client.ask('no-server', client.server(second))
        client.until(lambda: len(second.datagrams) >= 2)
        on_time(gaps(client.sends), [0.7] * (len(client.sends) - 1))
        client.until(lambda: client.count == len(client.sends) == len(first.datagrams) + len(second.datagrams))


def edits(probe):
    """New destinations or a new period start a round at once, on the same connection."""
    with Peer() as peer, Probe(probe) as client:
        client.ask(client.server(peer), 'on 60000 127.0.0.1')
        client.until(lambda: client.sends)
        for count, command in enumerate(('on 60000 127.0.0.2', 'on 500 127.0.0.2'), 1):
            client.wait(0.2)
            assert len(client.sends) == count
            edited = client.ask(command)['done'] / 1e9
            client.until(lambda: len(client.sends) > count)
            on_time([client.sends[count]], [edited], 0.2)
        client.until(lambda: len(client.sends) >= 5 and len(peer.datagrams) >= 5)
        on_time(gaps(client.sends[2:5]), [0.5, 0.5])
        assert [host for _, host in peer.datagrams[:5]] == ['127.0.0.1'] + ['127.0.0.2'] * 4
        assert client.connections == 1


def short_idle_limit(probe, period, limit, connections=4):
    """A server that ends unused associations early costs neither a round nor an extra datagram.

    Two ends in a row show its limit. Until then a round that comes during the setup after an end is lost.
    """
    with Peer(idle=limit) as peer, Probe(probe, 'sockets') as client:
        client.ask(client.server(peer), f'on {period} 127.0.0.1')
        client.until(lambda: len(client.sends) >= 4 and len(peer.datagrams) == len(client.sends), 7 * period / 1000)
        times = [at - client.sends[0] for at in client.sends[:4]]
        on_time(times, [0, *(number * period / 1000 for number in (1, 2, 3))])
        assert client.connections == connections, client.connections
        assert not client.other_texts, client.other_texts
        # A new server gets the usual limit again, which its first end does not lower.
        client.ask(client.server(peer))
        client.until(lambda: client.connections >= connections + 2, 4 * period / 1000)
        peer.idle = None
        client.until(lambda: len(client.sends) >= 6, 4 * period / 1000)
        assert client.connections == connections + 2, client.connections
        most = client.ask('take')['sockets']
        assert most == [1, 1], ('TCP and UDP sockets at once', most)


def short_idle_with_slow_setup(probe):
    """A 5.6 s idle end plus a 2.1 s handshake cannot reach the 7 s round.
    Preserve its grid without preemptively closing a live association or sending extra traffic.
    """
    def slow(stage, _):
        if stage == 'greeting':
            time.sleep(2.1)

    with Peer(idle=5.6, at=slow) as peer, Probe(probe, 'sockets') as client:
        client.ask(client.server(peer), 'on 7000 127.0.0.1')
        client.until(lambda: len(client.sends) >= 4 and len(peer.datagrams) == len(client.sends), 49)
        origin = client.sends[0]
        on_time([at - origin for at in client.sends], [0, 14, 28, 42])
        assert client.connections == len(peer.associations) == 4
        for association, following in zip(peer.associations, peer.associations[1:]):
            assert len(association.datagrams) == 1
            assert association.idle_closed is not None and association.ended is not None
            elapsed = association.idle_closed - association.datagrams[-1][0]
            print(f'Idle fixture: shutdown {elapsed:.6f}s, teardown {association.ended - association.idle_closed:.6f}s', flush=True)
            on_time([elapsed], [5.6])
            assert following.accepted >= association.idle_closed
        assert not client.other_texts, client.other_texts
        client.ask(client.server(peer))
        client.until(lambda: client.connections >= 6, 28)
        peer.idle = None
        client.until(lambda: len(client.sends) >= 6, 28)
        on_time([at - origin for at in client.sends], [0, 14, 28, 42, 49, 63])
        assert client.connections == 6 and client.ask('take')['sockets'] == [1, 1]


def unrelated_ends(probe, ends, connections):
    """An association that ends for another reason is replaced once, and later rounds share the new one.

    ends: seconds without a datagram until the end, by association and its number of datagrams until then
    """
    def at(stage, association):
        # Without a datagram of its own the next association has no limit.
        peer.idle = ends.get((association.index, len(association.datagrams)))

    with Peer(at=at) as peer, Probe(probe) as client:
        client.ask(client.server(peer), 'on 4000 127.0.0.1')
        client.until(lambda: len(client.sends) >= 6, 28)
        on_time([at - client.sends[0] for at in client.sends[:6]], [0, 4, 8, 12, 16, 20])
        assert client.connections == connections, client.connections
        assert not client.other_texts, client.other_texts


def late_round(probe, suspension):
    """A late round keeps a healthy association even beyond a learned idle limit."""
    with Peer(idle=4) as peer, Probe(probe) as client:
        client.ask(client.server(peer), 'on 5000 127.0.0.1')
        client.until(lambda: client.connections >= 3 and len(peer.associations) >= 3, 15)
        peer.idle = None        # This association will not actually end from idle.
        client.wait(0.2)
        healthy = peer.associations[2]
        assert healthy.ended is None
        resumed = client.suspend(suspension) - client.sends[0]
        client.until(lambda: len(client.sends) >= 4 and len(healthy.datagrams) >= 2)
        on_time([at - client.sends[0] for at in client.sends], [0, 5, resumed, 15], 0.2)
        assert client.connections == 3 and healthy.ended is None, client.connections
        assert [host for _, host in healthy.datagrams] == ['127.0.0.1'] * 2


def late_batches(probe):
    """After a suspension the rest of a round is not sent at once, and the next round keeps its time."""
    with Peer(replies=silent) as peer, Probe(probe) as client:
        client.ask(client.server(peer), 'on 4000 ' + ','.join(addresses(2000)))
        client.until(lambda: len(client.sends) >= BATCH)        # The others are due at 0.9, 1.8 and 2.7 s.
        client.suspend(4)
        client.until(lambda: len(client.sends) >= 2000 + BATCH)
        found = groups(client.sends[:2000 + BATCH])
        assert [size for _, size in found] == [BATCH, BATCH, BATCH, 2000 - 3 * BATCH, BATCH], found
        starts = [at for at, _ in found]
        assert min(gaps(starts)) > 0.4, found
        on_time(starts[4:], [8])


def replaced_destinations(probe, commands):
    """A server that starts while new destinations are still parsed never gets the old ones."""
    new = addresses(20_000) * 20    # Repeated, so that parsing also takes long on a fast computer.
    with Peer(replies=silent) as first, Peer(replies=silent) as second, Probe(probe) as client:
        client.ask(client.server(first), 'on 60000 127.0.0.1')
        client.until(lambda: client.sends)      # No other round to the old destination is due.
        values = {'new': 'on 60000 ' + ','.join(new), 'invalid': 'on 60000 ' + ','.join([*new, '1.2.3']),
                  'server': client.server(second)}
        for command in commands:
            client.ask(values.get(command, command))
            time.sleep(0.005)       # Parsing has begun.
        if 'new' in commands:
            client.until(lambda: len(second.datagrams) >= BATCH)
        else:
            client.until(lambda: client.text.startswith('Enter numeric'))
            client.wait(0.5)
            assert not second.associations
        assert [host for _, host in second.datagrams[:BATCH]] == (new[:BATCH] if 'new' in commands else [])
        assert {host for _, host in first.datagrams} == {'127.0.0.1'}


def invalid_input(probe):
    """An input that cannot be used stops the old rounds; the corrected one is used at once."""
    with Peer() as peer, Probe(probe) as client:
        client.ask(client.server(peer), 'on 100 127.0.0.1')
        for invalid, text in (('on 100 127.0.0.1,', None), ('on 100 127.0.0.x', 'Enter numeric'),
                              ('on 1x0 127.0.0.1', 'Period must be'), ('on 100 ,', 'Enter at least one')):
            client.wait(0.25)
            edited = client.ask(invalid)['done'] / 1e9
            client.wait(0.25)
            assert text is None or client.text.startswith(text), client.text
            assert text is None or sum(at > edited for at in client.sends) <= 1
            client.ask('on 100 127.0.0.1')
        client.until(lambda: client.text == 'Sending UDP Echo')
        assert client.connections == 1


def batches(probe):
    """A round above the limit is spread over its period, or over one batch per second."""
    with Peer(replies=silent) as peer, Probe(probe) as client:
        client.ask(client.server(peer), 'on 1000 ' + ','.join(addresses(2000)))
        client.until(lambda: len(client.sends) >= 4000)
        found = groups(client.sends[:4000])
        assert [size for _, size in found] == [BATCH, BATCH, BATCH, 2000 - 3 * BATCH] * 2, found
        on_time([at for at, _ in found], [0, 0.225, 0.45, 0.675, 1, 1.225, 1.45, 1.675])
        client.until(lambda: len(peer.datagrams) == len(client.sends))
        assert collections.Counter(host for _, host in peer.datagrams[:2000]) == \
            collections.Counter(addresses(2000))
        sent = len(client.sends)
        client.ask('on 30000 ' + ','.join(addresses(1000)))
        client.until(lambda: len(client.sends) == sent + 1000)
        found = groups(client.sends[sent:])
        assert [size for _, size in found] == [BATCH, 1000 - BATCH], found
        on_time([at for at, _ in found], [0, 1])
        client.ask('off')
        client.wait(0.3)
        assert len(client.sends) == sent + 1000 and client.connections == 1


def slow_relay(probe):
    """A relay keeps every batch in a receive buffer of ordinary size until it reads."""
    def pause(stage, association):
        if stage == 'datagram' and len(association.datagrams) % BATCH == 1:
            time.sleep(0.1)

    with Peer(replies=silent, at=pause) as peer, Probe(probe) as client:
        client.ask(client.server(peer), 'on 1000 ' + ','.join(addresses(2000)))
        client.until(lambda: len(client.sends) >= 2000)
        client.until(lambda: len(peer.datagrams) >= 2000, 1)


def long_rounds(probe):
    """Rounds that outlast their period follow each other without a queue; Off ends them at once."""
    with Peer(replies=silent) as peer, Probe(probe) as client:
        targets = addresses(65_536)
        client.ask(client.server(peer), 'on 1 ' + ','.join(targets))
        client.until(lambda: len(client.sends) >= 150_000, 30)
        done = client.ask('off')['done'] / 1e9
        client.wait(0.3)
        # One datagram may have been on its way to the system when Off returned.
        assert client.text == 'Off' and sum(at > done for at in client.sends) <= 1
        assert client.count == len(client.sends) and client.connections == 1


def one_family_refused(probe):
    """The second association fails and is repeated after 1, 2 and 4 s. The first is not disturbed."""
    with Peer(at=lambda stage, association: association.index == 0) as peer, Probe(probe) as client:
        client.ask(client.server(peer), 'on 500 127.0.0.1,::1')
        client.until(lambda: len(peer.associations) >= 5, 12)
        on_time(gaps([association.accepted for association in peer.associations[1:5]]), [1, 2, 4], 0.3)
        assert len(client.sends) >= 14 and max(gaps(client.sends)) < 0.9, gaps(client.sends)
        assert {host for _, host in peer.datagrams} == {'127.0.0.1'} and client.text == CLOSED


def retry_delays(probe):
    """The pauses between two attempts double up to 30 s."""
    with Peer(at=lambda stage, association: False) as peer, Probe(probe) as client:
        client.ask(client.server(peer), 'on 500 127.0.0.1')
        client.until(lambda: len(peer.associations) >= 7, 70, pause=0.1)
        on_time(gaps([association.accepted for association in peer.associations[:7]]), [1, 2, 4, 8, 16, 30], 0.3)
        assert not client.sends and client.text == CLOSED


def many_replies(probe):
    """Waiting replies are read in parts, so they do not hold back a due round."""
    with Peer(replies=lambda packet: [packet] * 300, whole=True) as peer, Probe(probe) as client:
        client.ask('stop-at 9', client.server(peer), 'on 400 127.0.0.1')
        assert client.ask('stopped')['stopped'] and client.io[-1][1] == -11, client.io
        client.wait(0.6)
        client.ask('resume')
        client.until(lambda: len(client.sends) >= 2)
        counts = [count for _, count in client.io]
        read = counts[counts.index(11):].index(11, 1) - 1
        assert 0 < read <= 128, read


def waiting(probe):
    """Without a server, its address or the statistics one attempt per second is made until Off."""
    with Probe(probe) as client:
        client.ask('on 20 127.0.0.1')
        client.wait(0.3)
        assert client.text == 'Waiting for SOCKS5 server' and not client.steps
        client.ask('no-listener')
        client.until(lambda: len(client.steps) >= 3)
        assert client.text == 'Waiting for SOCKS5 listener'
        on_time(gaps(client.steps[:3]), [1, 1], 0.3)
        # An edit repeats the attempt at once, so that the text belongs to the new input.
        edited = time.monotonic()
        client.ask('on 20 127.0.0.2')
        client.until(lambda: client.steps[-1] > edited)
        assert next(at for at in client.steps if at > edited) - edited < 0.3, (client.steps, edited)
        attempts = len(client.ask('off') and client.steps)
        client.wait(1.2)
        assert client.text == 'Off' and len(client.steps) == attempts
    with Peer() as peer, Probe(probe, 'no-statistics') as client:
        client.ask(client.server(peer), 'on 20 127.0.0.1')
        client.until(lambda: len(client.steps) >= 4)    # The address once and three attempts.
        assert client.text == 'Waiting for traffic statistics'
        assert client.steps[3] - client.steps[1] > 1.8 and not client.io


def resting(probe):
    """The service does nothing between two rounds, without a server, with an unusable input and after Off."""
    with Peer() as peer, Probe(probe) as client:
        for command, text in (('on 60000 127.0.0.1', 'Waiting for SOCKS5 server'),
                              (client.server(peer), 'Sending UDP Echo'),
                              ('on 1 127.0.0.x', 'Enter numeric'), ('off', 'Off')):
            client.ask(command)
            client.until(lambda: client.text.startswith(text))
            if text == 'Enter numeric':
                peer.end_associations()     # Nothing connects again until the input is corrected.
            client.wait(0.1)
            before = client.ask('processor')['processor']
            time.sleep(1)
            used = client.ask('processor')['processor'] - before
            assert used < 0.1, (text, used)
        assert client.connections == 1


def counting(probe):
    """The count appears at most twice per second, is exact at Off and starts again with On."""
    with Peer() as first, Peer() as second, Probe(probe) as client:
        client.ask(client.server(first), 'on 20 127.0.0.1')
        client.wait(1.7)
        shown = [(at, count) for at, text, count in client.states
                 if text == 'Sending UDP Echo' and at < client.sends[0] + 1.7]
        assert 3 <= len(shown) <= 5, shown
        assert all(after[0] - before[0] > 0.4 and after[1] > before[1] for before, after in zip(shown, shown[1:]))
        client.ask('on 30 127.0.0.2')
        client.wait(0.1)
        client.ask(client.server(second))
        client.wait(0.2)
        client.ask('off')
        client.until(lambda: client.text == 'Off' and
                     client.count == len(client.sends) == len(first.datagrams) + len(second.datagrams))
        sent = len(client.sends)
        client.ask('on 60000 127.0.0.1')
        client.until(lambda: client.text == 'Sending UDP Echo')
        assert client.count == 1 and len(client.sends) == sent + 1


def cycles(probe, environment=None):
    """No descriptor is left or closed twice, whatever ends an association.

    A family opens its next pair of sockets only after the last one is closed.
    """
    refuses = [False]
    with Peer(at=lambda stage, association: not refuses[0] and None) as peer, \
            Probe(probe, 'sockets', env=environment) as client:
        client.ask(client.server(peer), 'on 10 127.0.0.1,::1')
        client.until(lambda: len(client.sends) >= 4)
        client.ask('off')
        client.wait(0.1)
        before = client.ask('resources')['descriptors']
        for cycle in range(60):
            refuses[0] = cycle % 4 == 0
            client.ask(client.server(peer), 'on 10 127.0.0.1,::1')
            client.wait(0.01 * (cycle % 5))
            if cycle % 3 == 0:
                peer.end_associations()
            client.ask(*(['on 5 127.0.0.2'], ['no-server'], ['take'], [client.server(peer)])[cycle % 4])
            client.wait(0.01 * (cycle % 2))
            client.ask('off')
        client.wait(0.2)
        assert len(peer.associations) > 60, len(peer.associations)
        after = client.ask('resources')
        assert after['descriptors'] == before
        assert after['sockets'] == [2, 2], ('TCP and UDP sockets at once', after['sockets'])


def unanswered(probe):
    """Hundreds of rounds that nobody answers or even reads leave nothing behind."""
    finished = threading.Event()
    with Peer(at=lambda stage, _: stage != 'datagram' or finished.wait()) as peer, \
            Probe(probe, 'no-record') as client:
        try:
            client.ask(client.server(peer), 'on 5 ' + ','.join(addresses(BATCH)))
            client.until(lambda: client.count > 50_000, 30, pause=0.5)
            before = client.ask('resources')['memory']
            client.until(lambda: client.count > 450_000, 60, pause=0.5)
            grown = client.ask('resources')['memory'] - before
            client.ask('off')
            assert grown < 1 << 20, grown
        finally:
            finished.set()


def tests(build):
    found = {
        'cadence': cadence, 'lost connection': lost_connection, 'new server': new_server, 'edits': edits,
        'idle limit below the period': functools.partial(short_idle_limit, period=2500, limit=2),
        'idle limit far below the period':
            functools.partial(short_idle_limit, period=4000, limit=1.5, connections=5),
        'idle limit just before a round': short_idle_with_slow_setup,
        'one unrelated end': functools.partial(unrelated_ends, ends={(0, 2): 2}, connections=2),
        'two different ends': functools.partial(unrelated_ends, ends={(0, 1): 2, (1, 1): 3}, connections=3),
        'two ends and a longer pause between them':
            functools.partial(unrelated_ends, ends={(0, 1): 2, (1, 2): 2}, connections=3),
        'late round': functools.partial(late_round, suspension=2.4),
        'late round beyond learned idle limit': functools.partial(late_round, suspension=4.8),
        'late batches': late_batches, 'invalid input': invalid_input, 'one family refused': one_family_refused,
        'retry delays': retry_delays, 'many replies': many_replies, 'waiting': waiting, 'resting': resting,
        'counting': counting,
        'cycles': functools.partial(cycles, environment=build.checked),
    }
    return {name: functools.partial(test, build.probe) for name, test in found.items()}


def loads(build):
    """Tests that need the processor for themselves."""
    found = {
        'batches': batches, 'slow relay': slow_relay, 'long rounds': long_rounds, 'unanswered': unanswered,
        **{'destinations: ' + ', '.join(commands): functools.partial(replaced_destinations, commands=commands)
           for commands in (('new', 'server'), ('server', 'new'), ('no-server', 'new', 'server'),
                            ('new', 'no-server', 'server'), ('invalid', 'server'))},
    }
    return {name: functools.partial(test, build.probe) for name, test in found.items()}
