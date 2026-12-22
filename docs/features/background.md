# Background audio, location and Periodic UDP Echo

## Purpose and scope

This branch adds a Background tab with three independent switches: a silent WAV file played in a loop, continuous location and Periodic UDP Echo. Audio and location give iOS a reason to let the app, and with it the SOCKS5 server, go on running behind other apps and the lock screen. Each follows only its own switch, not Start and Stop of the server or the visible tab.

Periodic UDP Echo is an ordinary SOCKS5 client of the app's own server. It sends one zero byte to UDP port 7 of chosen IP addresses at a chosen period. For it the engine gets one read-only function that reports the running listener; the server screen stays the one of the main branch.

The branch builds on the UDP compatibility branch. Traffic statistics, server controls and the storage of all settings belong to other features. Nothing here guarantees that iOS keeps the app running.

## Functional behavior

### Silent audio

On plays `Silence.wav`, 50 ms of zero samples, in an endless loop. Other apps keep playing and their volume does not change. The app also asks iOS not to interrupt it for system alerts or a disconnected output, and plays on if iOS refuses. It uses no microphone and shows no playback controls.

Only the user ends On. No error and no interruption changes the choice. The app checks playback every 0.5 seconds and also follows the notifications of the system:

| What happens | What the app does |
| --- | --- |
| Interruption, media services lost or reset, decoder error | Starts again at once, then every 0.5 seconds without a limit. Such a signal during a start gives up that start and begins a new one at once. |
| Interruption ended, resuming recommended, app opened, files readable again | Tries at once if audio does not play. Otherwise checks playback at once. |
| Change of route, mute state, rendering or app state, advice not to resume | Checks playback at once. A pending retry keeps its time. |
| Player stopped without a signal, session settings changed | The next check finds it. A stopped player is started again; changed settings get a new player. |
| WAV file missing or damaged | Shows it and reads the file again only after On, a signal of the second row or reset media services. |
| Off | Ends every retry at once, stops the player and releases the audio session. If iOS refuses the release, the screen says so and another Off tries again. |

Each kind of signal acts at once at most three times in a row. Then the interval of 0.5 seconds holds until such signals have paused for a second, so a flood of notifications cannot cause a flood of starts.

A running system call cannot be cancelled. Off and On are accepted meanwhile, but nothing else starts before the call returns, and On after Off always waits for the release of the session. The screen shows such a wait. After 2 seconds it says that the transition is delayed, after 10 seconds that the app waits for the audio system, both with the step that has not returned.

The line below the state shows what the checks found. `Playback position advancing` and `Playback reported by the system` are both normal; the second one appears when the position gave no further evidence. `Playback progress is suspect` means that the system reports playback although the position has stood still for more than six seconds.

### Continuous location

On keeps one standard location session open with an accuracy of three kilometers, background updates and the location indicator of iOS. Coordinates are dropped. The screen shows how many updates came and when the last one came.

The app asks for permission once and only while it is on screen. With "While Using" permission a session starts only in the foreground and then goes on in the background. Missing or withdrawn permission and errors are shown, and location starts when permission is given again. The switch stays On.

### Periodic UDP Echo

On starts a round at once and then one round per period. A round sends one datagram with a single zero byte to UDP port 7 of every destination, through a SOCKS5 UDP association with the app's server. Replies are read and dropped: none is awaited, matched or counted, and sending goes on without them. `Destination IP` takes numeric IPv4 and IPv6 addresses separated by commas or line breaks. Equal addresses count once, and 65,536 different ones are the limit. Host names, ports, interface scopes and link-local addresses are refused. `Period (ms)` takes a positive whole number.

Every edit applies at once. The old round ends and a new one goes to the new destinations over the existing connection. Input that cannot be used stops the sending until it is corrected. Off closes the connections; a datagram that the system already has cannot be recalled.

All rounds keep the times that the first one sets. A round without a connection is skipped, not sent late or twice. Each address family has its own connection: after a failure it is tried again after 1, 2, 4, 8, 16 and then every 30 seconds, while the other family goes on.

`Sent` counts the datagrams that the system accepted since Echo was last switched on, including the one on its way while Off is chosen. It says nothing about delivery and changes on screen at most twice per second. The line above it shows the state, the reason of a refused input or connection, or the code of a send error.

## Implementation and ownership

`BackgroundKeepAlive` is what the screen observes. It holds both choices and the location manager and translates system notifications into a few signals. `LoopAudioService` decides and contains the only code that calls `AVAudioSession` and `AVAudioPlayer`. `PlaybackProgressMonitor` compares positions, and `RecoveryExecutionLease` holds execution time.

Decisions run on one serial queue and all audio calls, one at a time, on another. Neither waits for the main thread, also not to receive a notification. Choices and signals go through one small inbox in which equal signals merge. Every operation carries the numbers of the Off and of the resource loss that it knows, and checks before each call that they are still current. A late result or a report of an older player therefore changes nothing.

Two audio types are `@unchecked Sendable`, because the compiler cannot see their rules. In the private owner behind `LoopAudioService`, decisions belong to the first queue, the player and session to the second, and the rest to a lock that is never held during an outside call. In `RecoveryExecutionLease` everything changeable is behind one lock.

A recovery asks for finite execution time before its first audio call, once per failure and without renewal. It ends exactly once: on the calling thread when playback works again or Off is chosen, or in the handler of the system when time runs out. The recovery itself then goes on as long as iOS lets the app run.

The kind of process is determined once at the start. An app process uses background tasks of `UIApplication`. An app extension uses `performExpiringActivity`, because background tasks cannot be relied on there. The app is taken for an extension if the path of the first loaded image contains `.appex/`. SideStore and the normal mode of LiveContainer run it in an app process; the multitasking mode of LiveContainer runs it in the extension `LiveProcess`. LiveContainer replaces the bundle and executable path that a guest sees, but not this image path unless `Hide LiveContainer from dyld API` is on for the guest. With that option the extension is not recognized. Both modes run the guest alone in its process, so it shares its audio session with no other code and needs no other session settings.

`Info.plist` declares the background modes `audio` and `location`: the first lets the app keep playing in the background, the second lets it receive location there. It also holds the texts of the location question. LiveContainer applies its own `Info.plist` to its guests, which declares both modes too.

This branch stores both choices with the keys `background.silentAudio` and `background.continuousLocation`, Off at first. A choice reaches the audio service before it is stored. Another owner of the settings passes its own bindings and calls `syncAudio` for loaded values.

`PeriodicUDPEchoModel` holds the settings and what the screen shows. `PeriodicUDPEchoService` parses the input and owns the rounds. `Socks5UDPClient` owns one SOCKS5 connection with its UDP association. `PeriodicUDPEchoStore` reads and writes `periodic-udp-echo.json` in Application Support. `Socks5App` owns the model, so Echo goes on when iOS discards the window. An app with its own settings owner passes `save` to the model, which then opens no file, and hands over loaded or imported values with `restore`. Until then it gives the screen an `echoLock` text, which disables the inputs and is shown as the reason.

Edits are possible once the stored settings are known. A file that cannot be read stays unchanged, the inputs stay disabled, and Retry reads it again. After a failed write the edit stays and Retry writes it.

`Patches/hev-socks5-listener-info.patch` adds `hev_socks5_server_listener_info()`. From the moment before the workers start until Stop it reports the bound address and port of one worker, also for port 0. `Socks5ServerEndpoint` turns a wildcard address into a loopback address. The server screen passes the credentials of each run and says when the run ends.

Every edit, server run, On and Off takes a new number under one lock. The same lock covers the check of that number and one nonblocking system call. Work of an older number therefore sends nothing, even if a long list, a name lookup or a full socket holds it up. The Echo classes are `@unchecked Sendable` as well: whatever can change in them belongs to one serial queue or is behind a lock.

## Design rationale and resource cost

Audio needs one player, one timer and the 844 bytes of the WAV file, which is read and compared with the expected content once. The timer is strict during a recovery, may be combined with others by iOS while audio plays, and does not exist while audio is Off. The last 64 events and the times of the current operation, from the queue to the screen, are kept for tests only.

The position of a loop of 50 ms looks the same at checks 0.5 seconds apart. If it has not changed for 3 seconds, the monitor therefore takes a group of four samples at 0, 17, 48 and 91 ms, at most one group per 3 seconds. It suspects a stop only after two groups in a row in which playback that reports its position continuously or once per I/O buffer must have moved. If an I/O buffer holds a whole number of loops, for example exactly 50 or 100 ms, a standing position proves nothing and the monitor makes no claim.

A rebuild of the player after such a suspicion is implemented, once per stop and at least 30 seconds apart, but switched off by `speculativeRecoveryCertified`. It may be switched on only after its accuracy and false alarms have been checked on a real iPhone. Every other recovery is independent of it.

Echo works on one serial queue with one timer that is armed only for the next due step. While Echo is Off, the input is refused or the server is stopped, no timer is armed. There are at most two TCP and two UDP sockets, one pair for each address family in use, and only buffers of fixed size. Reading replies yields to a due round after 64 datagrams.

A relay keeps unread datagrams in its socket buffer. More than 512 destinations of one family are therefore sent in batches of 512, which are spread over nine tenths of the period and at most one second apart. A round never overlaps the next one.

The app's server ends an association after 60 seconds without a datagram. Rounds up to 55 seconds apart use one association as long as it lives. For longer pauses the service opens a new association five seconds before the round instead of sending extra traffic, and after a longer suspension of the app it does so at once. It learns a shorter limit of another server when that server first ends an unused association.

## Verification contract

| Environment | State |
| --- | --- |
| Minimum system | iOS 17.2 |
| Target system | iPhone with iOS 27 through SideStore or LiveContainer |
| Build | Xcode 27 with the iOS 27 SDK |
| Executed | Host tests on Linux and macOS, the app in an iOS 27 iPhone Simulator |
| Not executed | A device, SideStore, LiveContainer in either mode, iPad, cellular networks, energy use, the accuracy check for the rebuild after a suspicion |

No test therefore shows how a device treats the app in the background: during calls, Siri, other audio apps, route changes and a locked screen, or over hours.

`python3 Tests/Background/check_audio.py --out DIR` runs the host tests for audio and location. It compiles the production files with stand-ins for the Apple frameworks. Every case has its own process and runs with and without optimization, those that reach the audio session also with the API before iOS 27. On Linux the build without optimization also reports data races. The cases cover the table of Functional behavior, Off and blocked calls at every audio call, overlapping and flooding signals, execution time in both kinds of process, position checks for all usual buffer lengths, permission changes, the order of choices and their storage, and random sequences. A last pass removes one protection at a time, and the named test has to notice it.

On macOS, `check_audio_sdk.sh` checks the audio and location code against the iOS SDK and decodes the WAV file with Apple's decoder. `AsyncAudioUITests.swift` operates the audio switch in the Simulator: repeated and fast changes, relaunch and a stay behind the home screen. The run fails if iOS reports an audio call on the main thread.

`python3 Tests/Background/check_udp_echo.py --core ENGINE --out DIR` builds the production sources and runs all Echo host tests. ENGINE is the patched and built engine folder; further arguments select tests by name. An independent SOCKS5 server checks every byte of the protocol, refused setups, and Off, Stop and edits at each step from the address of the server to the last reply. Schedule tests measure intervals, late timers, skipped rounds, idle limits, batches, waiting replies, processor time, descriptors and memory. Further tests cover input, storage, the model and the listener report.

End-to-end tests send through the real engine to a receiver on UDP port 7, with IPv4, IPv6, credentials, restarts, pauses around 60 seconds and a suspended client. On Linux, injected faults cover interrupted, partial and dropped calls, and long lists must arrive completely. Other systems have only one IPv4 loopback address. The receiver uses `sudo -n` where port 7 needs it.

`Tests/Background/PeriodicUDPEchoUITests.swift` runs in the Simulator against `Tests/Background/udp_echo_receiver.py`. It covers waiting, sending, silent destinations, server restarts, edits, relaunch and the layout in both orientations.

## Operation and limitations

iOS can suspend or end the app at any time, and nothing recovers while it does not run. A system call that never returns blocks audio until the app is restarted. If other code in the same process changes the audio session, the app repairs the session but cannot prevent the change. Audio, location and Echo cost energy.

Longer delays of the server have been seen on an iPad with its screen off and under heavy UDP load. The cause is unknown, and the app does not raise thread priorities because of it.

Destinations receive real traffic, so use addresses that may be used this way. UDP port 7 is closed on most hosts; Echo does not need an answer.

Complete arrival is tested up to 16,384 datagrams per second and for 65,536 datagrams in five seconds. More, such as 65,536 per second, can exceed what a busy server reads in time. The system then drops the rest, which still counts as sent. The rate that an iPhone sustains is not measured.

The relay of a server must have the address family of the connection to it; otherwise the state text names this limit. The round in which another server first shows a shorter idle limit can be lost. The server screen writes credentials between single quotes, so a name or password that contains one reaches the engine changed or not at all.

## Related documents

The [baseline](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/main/docs/main-baseline.md) describes the unchanged app and engine. The [build and verification guide](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/main/docs/build-and-validation.md) describes the shared build and its evidence. [UDP compatibility](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/feature/udp-compat/README.md) describes the engine changes that this branch inherits. This file has an identical copy in `docs/features/background.md`.
