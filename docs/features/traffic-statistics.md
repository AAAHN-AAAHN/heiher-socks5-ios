# Peer socket I/O statistics

## Purpose and scope

Statistics shows how many bytes the application really exchanged with the operating system for each IP address, as a total since the server started and as the present speed. Every address that a socket of the server talks to has its own table, clients on the hotspot and destinations on the Internet alike. One more table adds them all up.

The feature consists of four patches that count inside the native engine, a small C interface for reading and adding to the counters, and the Statistics tab. It builds on the UDP compatibility feature and leaves its transport code as it is. Server settings, saved state, background execution and UDP Echo belong to other features. A feature that has sockets of its own can add them through `SocketIOWriter`.

## Functional behavior

### What is counted

The directions are named from the viewpoint of the address in the title of the table:

- **In** is the number of bytes that the operating system accepted for sending to this address.
- **Out** is the number of bytes that the application read from this address.

The two ends of a relayed connection are two sockets and are counted separately. A client that uploads 1,000 bytes adds 1,000 to its own Out and 1,000 to the In of the destination, so In + Out of Total grows by 2,000. Total is not the amount of unique content.

| Counted | Not counted |
| --- | --- |
| TCP and UDP data of client and destination sockets | Headers, acknowledgments and retransmissions of the operating system |
| SOCKS negotiation, credentials, requests and replies | Lookups of the system's name resolver |
| SOCKS headers of UDP datagrams and frames of UDP over TCP | Peeks, size probes and copies inside the engine |
| Input that was read and then rejected, and the part of a frame that arrived before an error | Bytes that a call was asked to transfer but did not |
| The same data again, when another call transfers it | Traffic that does not pass through the server |

Only the result of a completed call counts. A call that transfers 400 of 1,000 bytes adds 400, and a later error does not take them back. A truncated datagram adds the bytes that reached the buffer, an empty one adds none. A group of datagrams that Linux accepts as one segmented send adds its accepted length once. A successful write is no proof of delivery.

The address is that of the socket's peer: the connected address for TCP, the address of each message for UDP. All ports, connections, protocols and worker threads of one address share a table. IPv4 addresses in IPv6 form are shown as IPv4, and equal link-local addresses on different interfaces stay separate. Bytes whose peer is unknown or unspecified, or for whose address no memory was left, appear in a table named Unattributed. An address is an endpoint, not a person or a device.

### Tables

Total is always at the top. The table Unattributed follows if there are such bytes, then one table for each address in the order in which the addresses transferred their first byte in this run of the server. A new address is added at the end. Only Unattributed can appear above tables that are already there. All tables have the same rows and columns:

|  | In | Out | In + Out |
| --- | --- | --- | --- |
| **Spd.** | Speed since the previous update | Speed since the previous update | Sum of both speeds |
| **Vol.** | Bytes since the server started | Bytes since the server started | Sum of both volumes |

Speeds are bits per second from Kbps to Pbps, volumes are bytes from KB to PB, both in steps of 1,000 and always with two decimal places. A value is rounded once, half up, and only for display. In + Out is added before rounding and can therefore differ by 0.01 from the sum of the two values beside it. A value just below the next unit can read `1000.00 KB`. The text below the tables explains the values, the order of adding and rounding, and the two decimal places.

### Reading times

The screen reads the counters as soon as it comes to the front and then aims at each .0 and .5 second of the device clock. Speeds and volumes of all tables change together. A speed is the growth since the previous reading divided by the time that really passed, measured with a clock that never jumps. A reading that comes late does not cause additional ones.

The screen is in front while its tab is selected and the scene is active. At all other times it reads, calculates and draws nothing, while the engine continues to count. On return it shows its last values until the first reading replaces them. The speeds are then zero until the second reading, because the first one has no predecessor in this visit.

An address that appears while the counters are being read gets its table at the next reading, because an earlier address could be missing in this one. A reading that meets a counter in the middle of an update is dropped as a whole. One without room for all rows, because more than a thousand addresses appeared meanwhile, renews Total and the tables that it has room for, but adds none. In the last two cases the other values stay, a line below the tables says that an update is awaited, and the next reading follows at the next half second.

### Runs of the server

All values start from zero with each new run of the server. Stop, closed connections, a change of the tab and an inactive scene keep them. A start that fails, for example because the port is in use, and one that is stopped before the server runs keep the values of the last run as well. Nothing is saved: after a relaunch of the application the statistics are empty.

## Implementation and ownership

| Part | Responsibility |
| --- | --- |
| `Patches/hev-socket-meter-task.patch` | Task system: reports each completed socket transfer of a task |
| `Patches/hev-socket-meter-core.patch` | SOCKS core: the counters and the address of each transfer |
| `Patches/hev-socket-meter-server.patch` | Server: runs, accepted clients and the reading interface |
| `Patches/hev-socket-meter-writer.patch` | Server: the interface for sockets outside the engine |
| `Socks5/Statistics/TrafficStatistics.swift` | Speeds, units, rounding and the list of addresses |
| `Socks5/Statistics/TrafficStatisticsSampler.swift` | When the counters are read, and what a reading replaces |
| `Socks5/Statistics/TrafficStatisticsView.swift` | The tables and their explanation |
| `Socks5/Statistics/SocketIOWriter.swift` | The writer for other features of the application |
| `Socks5/AppRoot.swift` | The tabs of this branch's application |

### Counting

A task of the engine can have one observer. The functions of the task system that transfer socket data call it directly after each successful system call, before the task can be interrupted, with the socket, the address of the message and the number of bytes. This covers all `hev_task_io_socket` functions and the four socket ends of `hev_task_io_splice`, both with buffers and with the splice call of Linux. All socket data of the engine passes through these functions, so the relay code contains no counting and a further call of them needs none either.

The core sets the observer when it begins to serve a client. A message with an address counts for that address. All other bytes belong to the peer of a connected socket: for the client socket the address that the accept call returned, for the destination the address of the connection. These two are looked up once per connection.

Each worker thread has its own counters, one for each address, and is the only one to write them. A counter consists of 32-bit atomic words with a sequence number, because not all supported processors have larger ones. A reader adds the counters of all workers and never stops or delays them. It checks the sequence numbers and gives up if one changes. New addresses are registered with compare-and-swap. There is no lock between workers and no shared total.

With the first byte for an address in a run a worker draws a number from a shared sequence. The lowest number among the workers is the rank of the address, whichever worker served it first. Connecting alone does not give a rank. The worker makes the address visible before it draws. A reading notes the last number that was drawn when it began and leaves out the addresses with later ones. So it has every address up to that number, and no address can appear before one that is already shown.

Each run of the server has a number, the generation. The server raises it before its workers may start to serve, but after the last point at which a start can fail. Counters of older runs are not read any more and start from zero with their next byte. At the same moment the memory of the addresses that only ended workers knew is released, or with the next run if a reading or a writer is just using the list. The tables of ended workers are kept for later runs, so after a restart there are two for each worker.

### Interface

`hev-main.h` declares the functions. In all of them `received` is In and `sent` is Out.

- `hev_socks5_server_endpoint_generation` returns the number of the run.
- `hev_socks5_server_endpoint_try_stats` stores the total of all addresses.
- `hev_socks5_server_endpoint_try_rows` fills an array with one row for each address: `id`, `order`, `received`, `sent` and the address as text. Without an array it returns the number of rows.
- `hev_socks5_server_io_writer_new`, `_record` and `_free` manage a writer.

The two reading functions never wait. They return -1 if a counter was just being updated or a run was just starting. Row 0 holds the unattributed bytes, the others have no particular order. `id` identifies an address during one run, `order` is its rank. Total and rows are read one after the other, so they can differ by what was transferred in between. An address that appears during the copy is left out, otherwise an earlier one could be missing.

`TrafficStatisticsSampler` reads the generation, the total, the number of rows, the rows and again the generation, starts again if the number has changed, and publishes the result as one value with the rows sorted by rank. It decodes the text of an address only once. One task belongs to the visible screen and calls it; hiding the screen cancels the task.

`SocketIOWriter` is for one serial queue and its sockets. It records only bytes that a call has transferred, with the address of the real peer, for UDP that of the relay. It does not depend on the thread that runs the queue, works without a running server and can outlive several runs.

## Design rationale and resource cost

Counting directly at the system calls is the only place where the accepted length, partial progress and the real peer are known. Counting in the relay would need its own rule for each protocol step and would miss bytes when a step fails half way.

Counters per worker keep the common case cheap: a transfer costs one call through a pointer and a few writes to memory that no other thread writes. Only datagrams look up their address, in a hash table of the worker. The table suits tens of thousands of addresses: among 65,536 of them a datagram is compared with nine on average. The benchmark in the native tests states and enforces the limit for the additional cost.

A worker needs about 33 KB, most of it for its hash table, and the common list of addresses another 33 KB. An address needs about 120 bytes, and each pair of worker and address about 90 bytes.

Reading costs grow with the number of addresses and workers. They arise when the screen comes to the front and then twice per second, but only while it stays there. There is one timer for the whole screen and none for an address. Dropping a disturbed reading is simpler and cheaper than waiting for writers, and is rare because a counter is only unstable for some nanoseconds.

New addresses are more frequent, for example when a client contacts thousands of destinations, and must not cost a reading. So the array has room for a quarter more rows than were counted, and for at least 1,024 more. A row has 96 bytes, which are needed only during the reading.

The order of the tables comes from the engine, because only the engine knows which address was first between two readings. Showing a new address half a second later is better than moving tables when an earlier one is found.

## Verification contract

| Environment | State |
| --- | --- |
| Minimum system | iOS 17.2 |
| Target system | iPhone or iPad with iOS 27, installed through SideStore or run as a guest in LiveContainer |
| Build | Xcode 27.1 on GitHub Actions; the engine and its tests also with GCC on Linux |
| Executed | The engine with its tests and benchmark on macOS with the buffered transfers that the application uses, and on Linux with both transfer modes; the model, the reading rules and the writer on macOS and Linux; the functional tests of upstream on Linux; the application in an iPhone 16 Simulator with iOS 27.2 |
| Not executed | The application on a device, in SideStore or in LiveContainer |

`Tests/SocketIO/run.py --core CORE --mode MODE --out DIR` needs the built engine and a host with IPv6. MODE is `buffered`, as in the application, or `splice` for the original transfers on Linux. It compiles C programs against the engine and runs them optimized and under address, undefined behavior and, for the shared counters, thread sanitizers:

- the counter module: addresses, failed allocations, wrapped values, order, interrupted updates, change of the run, released workers, reading during heavy updates, updates that write to no memory of other workers, and the cost with 65,536 addresses;
- every observed function with partial, repeated and failed transfers, in all build variants of the task system;
- the address of accepted, connected, reset and unspecified peers;
- starts, failed starts and stops of the real server, readings during a start, and the writer on changing threads, during a start and without memory.

It then starts the real server on the loopback interface with clients at several IPv4 and IPv6 addresses. The clients count their own bytes for TCP, UDP, UDP over TCP, authentication, rejected input and broken frames, and the server must report exactly the same numbers for each address. One stream passes all workers of a server in turn, so that four and eight of them transfer and count for the same address at the same time. 200 restarts with four workers and changing order of the clients check the order of the tables and the reset.

`Tests/SocketIO/benchmark.py`, with the same arguments, builds the engine a second time without the four patches and gives both the same load in turn. It prints time and processor time for datagrams, streams and connections and the memory of idle associations, and fails if the metered engine exceeds the limits that the file explains.

`Tests/Statistics/run_checks.py --core CORE --out DIR` needs a Swift compiler. It checks speeds, units, rounding and order, the reading rules with scripted counters and clocks, and the writer together with the real library. It does not show that the screen is drawn correctly.

`Tests/Statistics/StatisticsUITests.swift` runs in the iOS Simulator. It sends traffic with known sizes, which differ between the directions, through the server of the application and compares the tables with it, in both orientations, after a change of the tab, a return from the background and a restart of the server. While bytes move in one direction only, this direction and In + Out must show a speed and the other one none.

## Operation and limitations

- Start the server and open Statistics. The values remain readable after Stop until the next start.
- The numbers are not those of the mobile network operator, of the network interface or of a VPN.
- Devices that share one address share one table. A device that changes its address gets another one.
- Total and the tables of the addresses can differ for a moment while data flows, because they are read one after the other.
- The half seconds are only aims, so the time between two updates can differ from 500 ms. If the device clock changes while the screen waits for its next reading, this reading keeps its old time. The following ones use the new clock.
- Memory and the cost of a reading have no upper limit. They grow with the addresses and the workers of one run.
- The counters have 64 bits and wrap. The screen calculates with floating-point numbers, which are exact up to 2^53 bytes, about 9 PB.

## Related documents

- [UDP compatibility](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/feature/udp-compat/docs/features/udp-compatibility.md)
- [Build and verification](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/main/docs/build-and-validation.md)
- [Documentation rules](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/main/docs/documentation.md)
- [Governing principles](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/main/docs/top-level-principles.md)
