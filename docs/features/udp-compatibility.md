# UDP compatibility

## Purpose and scope

The application forwards the UDP traffic of SOCKS5 clients, for example between Moonlight and Sunshine. This feature corrects what stops the native engine from doing that on iOS: clients that do not announce their UDP port, IPv4 senders in the address form of Darwin, datagrams above 1,500 bytes, datagrams of strangers, and errors of single datagrams that end a whole direction.

It consists of small patches for the engine and of their tests. The application itself is unchanged. Starting and stopping the server, traffic statistics, saved settings and background operation belong to other features. Everything else in the engine, such as CONNECT and authentication, works as it does upstream.

## Functional behavior

### Who may use an association

A client opens a TCP control connection and receives the address of a UDP relay socket. If the client announces its UDP port, the relay socket is connected to it and receives nothing else. If it announces port 0, the socket stays open until the first valid datagram arrives from the IP address of the control connection. The sender of that datagram becomes the peer of the association, and from then on only its datagrams count.

Each datagram is checked in this order:

1. It is complete and long enough for a header.
2. The reserved bytes and the fragment number are zero. SOCKS5 fragmentation is not supported.
3. The destination address is complete. A name is neither empty nor contains a zero byte.
4. While the peer is not settled, the sender is the client.

A datagram that fails is dropped alone. It reaches no destination and never settles the peer. Valid datagrams that wait behind it in the queue are served.

### Size of datagrams

A datagram passes unchanged in both directions, whether it is empty or has the largest size that UDP can carry: 65,507 bytes over IPv4 and 65,527 bytes over IPv6, including the SOCKS5 header on the side of the client. It is never cut or split. An answer that no longer fits behind its header is dropped alone, and so is a datagram for which no memory is available.

| Constant | Value | Meaning |
| --- | --- | --- |
| `UDP_BUF_SIZE` | 1,500 bytes | Present for every datagram without heap memory |
| `UDP_BUFFER_GROW_STEP` | 500 bytes | A larger need is rounded up to a multiple of this and allocated at once |
| `UDP_BUFFER_HOLD_SECONDS` | 300 seconds | A size stays available this long after its last need |
| `UDP_BUFFER_CLEANUP_SECONDS` | 60 seconds | Interval of the check that returns memory |

A datagram of 48,001 bytes makes room for 48,500 bytes. If the largest one after it has 30,001 bytes and arrives two minutes later, the buffer shrinks to 30,500 bytes between the fifth and the sixth minute, and the heap memory is returned between the seventh and the eighth. The check needs no packet to run. It is not a communication timeout, and it does not extend one.

### UDP inside the control connection

Clients that know this extension of the engine can send UDP as frames in the TCP connection (command 5). Sizes, names and buffers follow the same rules. The three bytes that are reserved in a datagram carry the lengths of a frame here. The length of its header must match its address.

A client that has finished sending still receives the answers to its requests until the association has been idle for its time. Without a request before, the association ends at once. It also ends at once after a frame that is malformed, too large for the available memory, or incomplete because the stream ends or pauses for that time. The complete frames before it are still forwarded, but nothing behind it can be read. An answer that cannot be written completely, for example because the client does not take it before the timeout, ends the association as well: behind a cut frame the client could read no other.

### Errors and the end of an association

- A datagram that cannot be sent is skipped, and the following ones are sent.
- An error message of the network, for example after a client closed its socket, ends no direction. Later requests and answers pass.
- If a socket cannot be registered, bound or read, the association ends at once and releases everything.
- An association ends with its control connection, or as described above if that connection carries the frames. Datagrams that arrived while it waited are still forwarded, up to one receive batch: ten of them, or fewer if a second one exceeds 1,500 bytes. One that arrives during another transfer and directly before the end can be lost, as it can upstream.
- An association without traffic ends after 60 seconds, also if no answer or no datagram at all ever arrived. It needs no CPU time while it waits.

## Implementation and ownership

| Patch | Purpose |
| --- | --- |
| `Patches/hev-udp-port-zero.patch` | Connects the relay socket only to an announced port |
| `Patches/hev-udp-sockaddr.patch` | Turns `AF_INET` senders of Darwin into the IPv4-mapped form |
| `Patches/hev-udp-peer-filter.patch` | Checks the header and the sender, then settles the peer |
| `Patches/hev-udp-dynamic-buffer.patch` | Sizes above 1,500 bytes and the return of their memory |
| `Patches/hev-udp-relay-errors.patch` | Limits an error to its datagram, ends an association that cannot work |
| `Patches/hev-netaddr-result.patch` | Recognizes the positive resolver errors of Darwin, which would otherwise cause a memory fault |
| `Patches/hev-udp-domain.patch` | Rejects unusable names and contradictory frame headers |
| `Patches/hev-udp-fixed-port.patch` | Lets associations of unknown clients share a configured port, but no port that the system chooses |
| `Patches/hev-udp-idle-timeout.patch` | Sets the default of `udp-new-timeout` to 60 seconds |

`Build/features.json` names the repository of each patch and the order in which they apply. `replaces` lists the tests of upstream that describe a behavior which a patch changes on purpose.

Almost all of the code is in `src/hev-socks5-udp.c` of the engine core. Datagrams are relayed only by `udp_recvmmsg` and `udp_sendmmsg`, frames only by `hev_socks5_udp_recvmmsg_tcp` and `hev_socks5_udp_sendmmsg_tcp`. Two more functions read bytes and drop them: `hev_socks5_server_udp_drain` in `src/hev-socks5-server.c` empties a relay socket before the client learns its address, and `udp_check_ctrl` reads the control connection to notice its end. Apart from the SOCKS5 handshake, an association transfers bytes only in these six functions. A size query does not transfer anything.

The task of an association owns its one heap buffer. The buffer grows before a datagram is read and shrinks after the batch with that datagram has been sent, so no pointer to it is in use at that moment.

## Design rationale and resource cost

Upstream keeps ten buffers of 1,500 bytes for each direction on the stack of the task and gives their pages back while the association is idle. That is enough for almost all traffic, so it stays. A permanent buffer for the largest datagram would cost every association 64 KB for each slot. Instead one heap block exists while large datagrams are in use. A batch contains at most one large datagram, which is why one block is enough.

The size of a datagram must be known before it is read, because the rest of a datagram that was cut is lost. Linux tells the size without copying anything. On Darwin the engine peeks at up to 1,500 bytes and asks again if a datagram has at least that size. This costs one more system call for each datagram, on Darwin two for a large one, and Linux loses its reception of several datagrams with one call. It is the main cost of this feature. On the other systems that upstream supports the engine does not ask for the size, because not every version can tell it. There a datagram of 1,500 bytes or more reserves the largest size until the next cleanup.

The memory rule needs the time of the last need for each step of 500 bytes, which is four bytes per step and no list of packets. The cleanup time is part of the normal wait of the task. There is no timer, thread or lock. A task with a heap buffer wakes up at most once a minute for it, a task without one does not.

Senders are compared in the engine and not by the kernel, because Darwin refuses to connect a socket to port 0. After the peer is settled and the queue is empty, the kernel filters.

Upstream ends an association that never had an answer after a pause of ten seconds, which also cuts one-way traffic. The same 60 seconds as for other associations avoid that. The price is that an abandoned one keeps its sockets and its task for up to 50 seconds longer.

## Verification contract

| Environment | State |
| --- | --- |
| Minimum system | iOS 17.2 |
| Target system | iPhone or iPad with iOS 27, installed through SideStore or run as a guest in LiveContainer |
| Build | Xcode 27.1 on GitHub Actions; the engine and its tests also with GCC or Clang on Linux |
| Executed | `Tests/udp_checks.py` on macOS with the buffered transfers that the application uses, and on Linux with both transfer modes of the engine; the functional tests of upstream on Linux |
| Not executed | The application on a device, in SideStore or in LiveContainer; a session of Moonlight and Sunshine; by the workflow of this repository, the engine on Windows or FreeBSD |

`Tests/udp_checks.py --core CORE --mode MODE --out DIR` runs everything for a built engine. It needs Python, a C compiler, Git and IPv6 on the loopback interface.

- C tests include the patched source files unchanged, once with address and undefined behavior sanitizers and once optimized. They compare the rounding and time rules with a complete packet history. They cover failed allocations, answers cut for lack of memory, the return of memory while traffic goes on, every pair of header length and address type of a frame, frames cut at any byte by the end of the stream, an error or a pause, failing sends and receives, first senders, relay ports, scopes and names. Complete associations run from the first registration to the last released byte.
- One C test runs an association over more than nine minutes with the clock of the buffer running 20 times faster. The sockets, tasks and timers are real.
- Network tests start the server with the default values of the application, but with a free TCP port and, as recommended, UDP port 0; some use a fixed UDP port or other values. IPv4 and IPv6 clients on the loopback interface use all sizes in both directions, queues of good and bad datagrams, strangers, errors, simultaneous associations, fixed ports, and the end of associations. One association without answers waits the real 60 seconds.
- A benchmark compares the CPU time of small datagrams with the unpatched engine. More than twice the time is a failure. Growing, shrinking and releasing the buffer once must take less than 0.1 milliseconds.

On macOS the tests use the real system calls of Darwin. On Linux they also run the code for Darwin and for the remaining systems, with replaced system calls.

The functional tests of upstream must pass except for four: two expect that a fixed port is refused to a second client, one that a large datagram is lost, and one that the kernel rejects a stranger before the first datagram.

These are host tests. The build for iOS shows that the code compiles for the device, not how it behaves there. The code for Windows and FreeBSD is kept, but the workflow of this repository neither builds nor runs it.

## Operation and limitations

Set **UDP Listen Port** to `0`. Every association then has its own port. The field starts with 1080, and neither this default nor a saved value is changed.

With a fixed port several associations share one port. This works for clients that announce their UDP port. If more than one association comes from clients that do not announce it, whether from several devices or from one, nothing in a datagram tells to which association it belongs. The symptoms are:

- Answers are attributed to another association.
- Answers do not arrive and the client reports a timeout.
- When one association closes, the traffic of others stops.

The socket towards the destinations is bound once, for the address family of the first destination. With `0.0.0.0` as the outgoing IPv4 address (`bind-address-v4`), which is the default, an association that sends to an IPv4 destination first can lose the answers of IPv6 destinations. The reverse order works, and an empty address works in both orders. Neither the rule nor the default is changed.

- Keep the UDP listen address (`udp-listen-address`) empty, which is the default. The reply to the client then names the address that the client has reached. With `::` or `0.0.0.0` a client that does not announce its port receives this wildcard as the address of the relay.
- The peer check is no authentication. Another program with the IP address of the client, for example behind the same router, can send the first datagram.
- A destination name is resolved for each datagram that contains it.
- iOS stops the engine while the application is suspended. No datagram passes in that time, and the cleanup of buffers waits as well.
- The engine option `udp-copy-buffer-nums` keeps its default of ten, which the application never changes. Much larger values overflow the task stack, as they do upstream.

## Related documents

- [Shared baseline](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/main/docs/main-baseline.md)
- [Build and verification](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/main/docs/build-and-validation.md)
- [Documentation rules](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/main/docs/documentation.md)
- [Governing principles](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/main/docs/top-level-principles.md)
