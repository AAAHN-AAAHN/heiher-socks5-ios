# Background audio, location and Periodic UDP Echo

## Purpose and scope

This branch adds a Background tab with three independent switches: a silent WAV file played in a loop, continuous location and Periodic UDP Echo. Audio and location give iOS a reason to let the application, and with it the SOCKS5 server, go on running behind other applications and the lock screen. Each follows only its own switch, not Start and Stop of the server or the visible tab.

Periodic UDP Echo is an ordinary SOCKS5 client of the application's own server. It sends one zero byte to UDP port 7 of chosen IP addresses at a chosen period. For it the engine gets one read-only function that reports the running listener; the server screen stays the one of the main branch.

The branch builds on the UDP compatibility branch. Traffic statistics, server controls and the storage of all settings belong to other features. Nothing here guarantees that iOS keeps the application running.

## Functional behavior

### Silent audio

On plays `Silence.wav`, 50 ms of zero samples, in an endless loop. Other applications keep playing and their volume does not change. The application also asks iOS not to interrupt it for system alerts or a disconnected output, and plays on if iOS refuses. Inside another application's process it does not ask, and the screen says that playback is best effort. It uses no microphone and shows no playback controls.

Only the user ends On; no error or interruption changes the choice. The application checks playback every 0.5 seconds and also follows the notifications of the system:

| What happens | What the application does |
| --- | --- |
| Interruption | Starts the same player again at once. |
| Decoder error | Starts a new player at once. |
| Media services lost or reset | Sets up the session again and starts a new player at once. |
| Interruption ended, resuming recommended, application opened, files readable again | Tries at once if audio does not play. Otherwise checks playback at once. |
| Change of route, mute state, rendering or application state, advice not to resume | Checks playback at once. A pending retry keeps its time. |
| Player stopped without a signal, session settings changed | The next check finds it. A stopped player is started again; changed settings get a new player. |
| WAV file missing or damaged | Shows it and reads the file again only after On, reset media services or a signal of the row `Interruption ended`. |
| Off | Ends every retry at once, stops the player and releases the audio session. If iOS refuses the release, the screen says so and another Off tries again. |

If a start fails, the next one follows 0.5 seconds later and goes one step further: the same player, then a new player, then a new setup of the session with a new player. After that, new players are tried at the same interval without a limit. The setup is repeated every 30 seconds, and also with a try after a signal of the row `Interruption ended`. Playback that ends within 0.5 seconds of its start counts as a failure too, but only from the third time in a row on: the fourth start uses a new player, and the fifth sets up the session as well. Another report of a stop during a wait does not shorten it. A signal during a running call is not lost: playback is checked or started again as soon as that call has returned.

Each kind of signal acts at once at most three times in a row. Then the interval of 0.5 seconds holds until such signals have paused for a second, so a flood of them cannot cause a flood of starts.

A running system call cannot be cancelled. Off and On are accepted meanwhile, but no other audio call starts before the call returns, and On after Off always waits for the release of the session. The screen shows such a wait. While On is chosen it says after 2 seconds that the transition is delayed and after 10 seconds that the application waits for the audio system, both with the step that has not returned. After Off it shows `Off — waiting for system completion` until the call returns.

The line below the state shows what the checks found. `Playback position advancing` and `Playback reported by the system` are both normal; the second one appears when the position gave no further evidence. `Playback progress is suspect` means that the system reports playback although the position has stood still for more than six seconds.

### Continuous location

On keeps one standard location session open with an accuracy of three kilometers, background updates and the location indicator of iOS. Coordinates are dropped. The screen shows the number of updates and when the last one came.

The application asks for permission only while it is on screen, once for each time that the switch is turned on or iOS takes an answer back. A session starts only in the foreground, with either permission, and then goes on in the background. Missing or withdrawn permission and errors are shown, and location starts when permission is given again. The switch stays On.

### Periodic UDP Echo

On starts a round at once and then one round per period. A round sends one datagram with a single zero byte to UDP port 7 of every destination, through a SOCKS5 UDP association with the application's server. Replies are read and dropped: none is awaited, matched or counted, and sending goes on without them. `Destination IP` takes numeric IPv4 and IPv6 addresses separated by commas or line breaks. Equal addresses count once, and 65,536 different ones are the limit. Host names, ports, interface scopes, IPv6 link-local addresses and IPv6 multicast addresses of any scope but the global one are refused. `Period (ms)` takes a positive whole number.

Every edit applies at once. The old round ends and a new one goes to the new destinations over the existing connection. Input that cannot be used stops the sending until it is corrected. Off closes the connections; a datagram that the system already has cannot be recalled.

All rounds keep the times that the first one sets. A round without a connection is skipped, not sent late or twice. Each address family has its own connection: after a failure it is tried again after 1, 2, 4, 8, 16 and then every 30 seconds, while the other family goes on.

`Sent` counts the datagrams that the system accepted since Echo was last switched on, or since the application was started if that was later. The one on its way while Off is chosen counts as well. The number says nothing about delivery, and it changes on screen at most twice per second while the line above it stays the same. That line shows the state, the reason of a refused input or connection, or the code of a send error.

## Implementation and ownership

`BackgroundKeepAlive` is what the screen observes. It holds both choices and the location manager and translates system notifications into a few signals. `LoopAudioService` decides and contains the only code that calls `AVAudioSession` and `AVAudioPlayer`. `PlaybackProgressMonitor` compares positions, and `RecoveryExecutionLease` holds execution time.

Decisions run on one serial queue and all audio calls, one at a time, on another. Neither waits for the main thread. iOS posts most of its audio notifications there, so a blocked main thread delays them; the check every 0.5 seconds does not depend on it. Choices and signals go through one small inbox in which equal signals merge. Every operation carries the numbers of the Off and of the resource loss that it knows, and checks before each call that they are still current. A late result or a report of an older player therefore changes nothing.

Two audio types are `@unchecked Sendable`, because the compiler cannot see their rules. In `LoopAudioService`, decisions belong to the first queue, the player and session to the second, the subscriptions to the main actor, and the rest to a lock that is never held during an outside call. In `RecoveryExecutionLease` everything changeable is behind one lock.

A recovery asks for finite execution time once per failure and without renewal: before its first audio call, or at once if a check still runs when a stop is reported. It ends exactly once: on the calling thread when playback works again or Off is chosen, or in the handler of the system when time runs out. The recovery itself then goes on as long as iOS lets the application run.

`ProcessKind` tells once at the start what kind of process runs the application. It takes the path of the program that iOS has started from the list of loaded images and compares it, with links resolved, with the main bundle:

| Path of the program | The application runs | Execution time | Requests about alerts and a disconnected output |
| --- | --- | --- | --- |
| In the main bundle | As itself, for example installed by SideStore | Background task of `UIApplication` | Made |
| Contains `.appex/` | In the extension `LiveProcess`, the multitasking mode of LiveContainer | `performExpiringActivity`, as an extension cannot rely on background tasks | Made |
| Elsewhere or unknown | As a guest in another application's process, as in the normal mode of LiveContainer | Background task of `UIApplication` | Not made |

In the first two cases the process and its audio session are the application's own. A guest may share the session with a host, which has not agreed to such requests. No host coordinates its session with a guest, so there is no code for one.

LiveContainer replaces the bundle and executable path that a guest sees, but the list of images only with its option `Hide LiveContainer from dyld API`. The application then recognizes a guest by the environment variable `LC_HOME_PATH` and the extension by `LP_HOME_PATH`. Older versions of LiveContainer do not set the second one; with that option the application counts there as a guest in both modes.

`Info.plist` declares the background mode `audio` to keep playing and `location` to receive location in the background. It also holds the texts of the questions for location and for the local network. The entries for a single window and for the local network are the same as in server control, because both branches start the server. Guests of LiveContainer get the modes of its own `Info.plist`, which has both too.

This branch stores both choices with the keys `background.silentAudio` and `background.continuousLocation`, Off at first. A choice reaches the audio service before it is stored. Another owner of the settings passes its own bindings and calls `syncAudio` for loaded values.

`PeriodicUDPEchoModel` holds the settings and what the screen shows. `PeriodicUDPEchoService` parses the input and owns the rounds. `Socks5UDPClient` owns one SOCKS5 connection with its UDP association. `PeriodicUDPEchoStore` reads and writes `periodic-udp-echo.json` in Application Support. `Socks5App` owns the model, so Echo goes on when iOS discards the window. An application with its own settings owner passes `save` to the model, which then opens no file, and hands over loaded or imported values with `restore`. Until then it gives the screen an `echoLock` text, which disables the inputs and is shown as the reason.

Edits are possible once the stored settings are known. A file that cannot be read stays unchanged, the inputs stay disabled, and Retry reads it again. A damaged file is reported and its content is lost: the inputs show the first values, and the next edit or Retry replaces it. After a failed write the edit stays and Retry writes it.

`Patches/hev-socks5-listener-info.patch` adds `hev_socks5_server_listener_info()`. From the start of the workers until Stop it reports the bound address and port of one worker, also for port 0. `Socks5ServerEndpoint` turns a wildcard address into a loopback address. The server screen passes the credentials of each run and says when the run ends.

Every edit, server run, On and Off takes a new number under one lock. The same lock covers the check of that number and one nonblocking system call. Work of an older number therefore sends no datagram, even if a long list, a name lookup or a full socket holds it up; after an edit only a connection that is still being set up goes on. The Echo classes are `@unchecked Sendable` as well: whatever can change in them belongs to one serial queue or is behind a lock.

## Design rationale and resource cost

Audio needs one player, one timer and the 844 bytes of the WAV file, which is read and compared with the expected content once. The timer is strict during a recovery, may be combined with others by iOS while audio plays, and does not exist while audio is Off. The last 64 events and the times of the current operation, from the queue to the screen, are kept for tests only.

The position of a loop of 50 ms looks the same at checks 0.5 seconds apart. If it has not changed for 3 seconds, the monitor therefore takes a group of four samples at 0, 17, 48 and 91 ms, at most one group per 3 seconds. It suspects a stop only after two groups in a row in which playback that reports its position continuously or once per I/O buffer must have moved. If an I/O buffer holds a whole number of loops, for example exactly 50 or 100 ms, a standing position proves nothing and the monitor makes no claim.

A rebuild of the player after such a suspicion is implemented, once per stop and at least 30 seconds apart, but switched off by `speculativeRecoveryCertified`. It may be switched on only after its accuracy and false alarms have been checked on a real iPhone. Every other recovery is independent of it.

Echo works on one serial queue with one timer that is armed only for the next due step. While Echo is Off, the input is refused or the server is stopped, no timer is armed. There are at most two TCP and two UDP sockets, one pair for each address family in use, and only buffers of fixed size. A family opens its next pair only after the last one is closed. Reading replies yields to a due round after 64 datagrams.

A relay keeps unread datagrams in its socket buffer. More than 512 destinations of one family are therefore sent in batches of 512, which are spread over nine tenths of the period and at most one second apart. A round never overlaps the next one.

The application's server ends an association after 60 seconds without a datagram. Echo reuses a live association, even after a long pause, without sending extra traffic to keep it alive. While the same configuration and address family remain in use, only an observed control or relay failure ends the association. After an unused association actually ends, Echo prepares the next connection for the original round grid. Two similar ends indicate a shorter idle limit. Measured setup time helps schedule the next reachable round when the immediate one cannot be reached. A round that passes without a connection is skipped, never added to a later round.

## Verification contract

| Environment | State |
| --- | --- |
| Minimum system | iOS 17.2 |
| Target system | iPhone or iPad with iOS 27, installed through SideStore or run as a guest in LiveContainer |
| Build | Xcode 27.1 and its iOS SDK on GitHub Actions |
| Executed | Host tests on Linux and macOS, the application in an iPhone 16 Simulator with iOS 27.2 |
| Not executed | The application on a device, in SideStore or in either mode of LiveContainer; cellular networks, energy use, the accuracy check for the rebuild after a suspicion |

No test therefore shows how a device treats the application in the background: during calls, Siri, other audio applications, route changes and a locked screen, or over hours. Statements about LiveContainer come from its source code.

`python3 Tests/Background/check_audio.py --out DIR` runs the host tests for audio and location. It compiles the production files with stand-ins for the Apple frameworks. Every case has its own process and runs with and without optimization, those that reach the audio session also with the API before iOS 27. On Linux the build without optimization also reports data races. The cases cover the table of Functional behavior, the steps of a recovery, Off and blocked calls at every audio call, overlapping and flooding signals, execution time and session requests in all three kinds of process, position checks for all usual buffer lengths, permission changes, the order of choices and their storage, and random sequences. A last pass removes one protection at a time, which the named test has to notice.

On macOS, `bash Tests/Background/check_audio_sdk.sh` checks the audio and location code against the iOS SDK and decodes the WAV file with Apple's decoder. `Tests/Background/AsyncAudioUITests.swift` operates the audio switch in the Simulator: repeated and fast changes, relaunch and a stay behind the home screen. It expects the line about best effort only when it sets LiveContainer's variable. The run fails if iOS reports an audio call on the main thread.

`python3 Tests/Background/check_udp_echo.py --core ENGINE --out DIR` builds the production sources and runs all Echo host tests. ENGINE is the patched and built engine folder; further arguments select tests by name. An independent SOCKS5 server checks every byte of the protocol, refused setups, and Off, Stop and edits at each step from the address of the server to the last reply. Schedule tests measure intervals, late timers, skipped rounds, retry delays, idle limits, batches, waiting replies, processor time, open sockets, descriptors and memory. One in which everything is right except a time is reported as `LATE` and gets a second attempt alone, because a busy computer can cause that; every other difference fails at once. Further tests cover input, storage, the model and the listener report. The independent test peer records the actual successful idle-triggered control shutdown separately from completion of its cleanup, so the idle-time assertion measures the closure, not the fixture thread’s later teardown. Both the exact timing tolerance and the requirement that teardown completes remain unchanged; the two measured intervals are printed for diagnosis. For finite waits on macOS, the independent test peer uses a one-shot critical kqueue timer alongside socket-read events to limit timer coalescing, closes the queue after the wait, and still checks the same monotonic idle deadline. Infinite waits and non-macOS hosts use the original select path. This only changes the test peer, not the application or its server; a real delayed shutdown still fails the original time assertion.

End-to-end tests send through the real engine to a receiver on UDP port 7, with IPv4, IPv6, credentials, outgoing addresses, restarts, pauses around 60 seconds and a suspended client. On Linux, injected faults cover interrupted, partial, late and dropped calls and name lookups that wait, and long lists must arrive completely; elsewhere the run reports these tests as `NOT RUN`. Other systems have only one IPv4 loopback address. The receiver uses `sudo -n` where port 7 needs it.

`Tests/Background/PeriodicUDPEchoUITests.swift` runs in the Simulator against `Tests/Background/udp_echo_receiver.py`. It covers waiting, sending, silent destinations, server restarts, edits, relaunch and the layout in both orientations.

## Operation and limitations

iOS can suspend or end the application at any time, and nothing recovers while it does not run. A system call that never returns blocks audio until the application is restarted. If other code in the same process changes the audio session, the application repairs the session but cannot prevent the change. Audio, location and Echo cost energy.

Longer delays of the server have been seen on an iPad with its screen off and under heavy UDP load. The cause is unknown, and the application does not raise thread priorities because of it.

Destinations receive real traffic, so use addresses that may be used this way. UDP port 7 is closed on most hosts; Echo does not need an answer. Multicast and broadcast destinations need an entitlement that the application does not have.

iOS asks for access to the local network when the first datagram goes to an address in it, and only while the application is on screen. Without that access nothing reaches local destinations, although `Sent` goes on.

Complete arrival is tested up to 16,384 datagrams per second and for 65,536 datagrams in five seconds. More, such as 65,536 per second, can exceed what a busy server reads in time. The system then drops the rest, which still counts as sent. The rate that an iPhone sustains is not measured.

The relay of a server must have the address family of the connection to it; otherwise the state text names this limit, or says that the server rejected the association. With another server that ends unused associations sooner, rounds during setup may be lost when the actual end is too close to the next round, especially if setup itself is slow. The server screen writes credentials between single quotes, so a name or password that contains one reaches the engine changed or not at all.

With destinations of both address families Echo opens two connections at once. If they are the first ones after the launch, the original engine can end the process, as the [README of main](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/main/README.md#operation-and-limitations) explains. Server control removes both limits.

## Related documents

- [UDP compatibility](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/feature/udp-compat/docs/features/udp-compatibility.md)
- [Build and verification](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/main/docs/build-and-validation.md)
- [Documentation rules](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/main/docs/documentation.md)
- [Governing principles](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/main/docs/top-level-principles.md)
