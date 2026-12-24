"""CPU time of small datagrams: the patched engine against the unpatched one it was made from."""
import resource
import subprocess

from udp_client import PLAIN, Server, arrival, datagram, encode, pattern

HOST = '127.0.0.1'
LIMIT = 2  # The patched engine may use this many times the CPU time of the unpatched one.
BURST = 16
BURSTS = 600
REPEATS = 12  # The smallest of many short runs counts, other programs disturb some of them.


def build(core, mode, folder):
    """The committed sources of the engine without the patches, built like the patched engine."""
    for repository in ('.', 'src/core', 'third-part/hev-task-system', 'third-part/yaml'):
        target = folder / repository
        target.mkdir(parents=True, exist_ok=True)
        archive = subprocess.check_output(['git', '-C', core / repository, 'archive', 'HEAD'])
        subprocess.run(['tar', '-x', '-C', target], check=True, input=archive)
    splice = mode == 'splice'
    result = subprocess.run(['make', '-C', folder, '-j3', f'ENABLE_IO_SPLICE_SYSCALL={splice:d}',
                             'CFLAGS=' + '-DENABLE_IO_SPLICE_SYSCALL' * splice, 'exec'],
                            text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    assert result.returncode == 0, 'The unpatched engine does not build:\n' + result.stdout[-3000:]
    return folder / 'bin/hev-socks5-server'


def children():
    usage = resource.getrusage(resource.RUSAGE_CHILDREN)
    return usage.ru_utime + usage.ru_stime


def cost(binary, out, size):
    """Microseconds of server CPU time per relayed datagram."""
    before = children()
    with Server(binary, out, main={'workers': 1}) as server, datagram(HOST) as destination, \
            server.associate(known=True) as (_, udp):
        payload = pattern(size)
        request = PLAIN + encode(*destination.getsockname()) + payload
        for burst in range(BURSTS):
            for _ in range(BURST):
                udp.send(request)
            for number in range(BURST):
                destination.sendto(*arrival(destination, f'Request {number + 1} of burst {burst + 1}'))
            for number in range(BURST):
                data, _ = arrival(udp, f'Answer {number + 1} of burst {burst + 1}')
                # The unpatched engine writes a wrong address into the header on Darwin.
                assert data.endswith(payload), f'Answer {number + 1} of burst {burst + 1} is wrong: {data[:40]}'
    return (children() - before) * 1e6 / (2 * BURSTS * BURST)


def compare(core, mode, out):
    unpatched, patched = build(core, mode, out / 'unpatched'), core / 'bin/hev-socks5-server'
    failed = []
    for size in (64, 1200):
        costs = {unpatched: [], patched: []}
        for _ in range(REPEATS):
            for binary in costs:
                costs[binary].append(cost(binary, out, size))
        before, now = min(costs[unpatched]), min(costs[patched])
        print(f'{size} bytes: {before:.2f} us per datagram unpatched, {now:.2f} us patched, ratio {now / before:.2f}')
        failed += [size] * (now > LIMIT * before)
    assert not failed, f'More than {LIMIT} times the CPU time for {failed} bytes'
