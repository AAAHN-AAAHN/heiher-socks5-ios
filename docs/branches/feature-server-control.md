# Server configuration and lifecycle control

## Purpose and scope

This feature turns the server form of the application into a typed, validated configuration and gives one object the ownership of the running engine. It decides when a server may start, how a running server takes new settings, and what Stop means at every moment of a start.

It consists of the configuration model, the controller, the server form with its Start and Stop buttons, four patches for the native engine, two of them for its start and stop paths, one for its crash handlers and one for addresses that cannot be resolved, and two entries of the application's `Info.plist`. It does not save anything: configuration and running state last as long as the process. Saving belongs to the settings feature, which reuses these parts unchanged. Background execution, traffic statistics and UDP changes are not part of this feature.

## Functional behavior

### Configuration

The form has the eleven options of the application: Workers, Listen Address, Listen Port, UDP Listen Address, UDP Listen Port, Bind IPv4 Address, Bind IPv6 Address, Bind Interface, Auth Username, Auth Password and Listen IPv6 only. The defaults are 4 workers, listening on `::` port 1080 for TCP and port 1080 for UDP, outgoing addresses `0.0.0.0` and `::`, and empty text for everything else. IPv6 only is off, so the default listener serves IPv4 and IPv6 clients.

Every value stays text while it is edited. Validation happens when a start is requested:

- Workers must be 1 to 64, Listen Port 1 to 65535 and UDP Listen Port 0 to 65535.
- Addresses, interface and credentials must each be one line of at most 255 UTF-8 bytes without control characters, U+FFFE or U+FFFF.
- Username and password must both be set or both be empty. One without the other never starts a server, so a half-entered login cannot open an unauthenticated one.

Addresses and interface names are not resolved or probed before the start. If the engine cannot listen on the Listen Address and Listen Port, the start fails and the status text says so. The engine uses the bind addresses, the interface, and the UDP listen address and port only when a client needs them. With a wrong one the status stays Running, and the connections or UDP associations of the clients fail.

### Start and edits

Start runs the values that are in the form at that moment. While a server runs, the inputs and the Start button are disabled. A change that still reaches the controller, such as text that was being composed or a value set by another part of the application, stops the server and starts it with the new values after the old engine call has returned. Several changes in a row start only the last one.

A start can fail in two ways: validation refuses the values, or the engine returns by itself, for example because the port is in use. In both cases the status text reports it, the inputs become editable again and nothing runs. From then on only an explicit request starts the server. Correcting a field does not start it, not even when the text becomes valid, and the same failed values are not tried again automatically. An invalid change to a running server stops it and waits for Start in the same way.

### Stop

Stop ends the current server, cancels a replacement that is waiting for it, and clears the message of a failed start. It is therefore enabled while a server runs and also after a failed start. When the status text says Stopped, the engine call has returned and the port is free. Stop ends the server only; it does not change other services of the application, such as background audio.

The status text describes the engine call. Running means that the call is active, not that a client has already been served.

## Implementation and ownership

| Part | Responsibility |
| --- | --- |
| `Socks5/Server/ServerSettings.swift` | The eleven values, their limits and the YAML text for the engine |
| `Socks5/Server/ServerController.swift` | The one running engine call and the latest request |
| `Socks5/Socks5App.swift` | Lifetime of the controller, the form values and the requested state |
| `Socks5/AppRoot.swift` | Connects the form to the controller |
| `Socks5/ContentView.swift` | The form |
| `Patches/hev-server-lifecycle.patch` | The engine call `hev_socks5_server_prepare` |
| `Patches/hev-server-startup-stop.patch` | Start and stop races inside the engine |
| `Patches/hev-server-signals.patch` | Crash handlers of the process |
| `Patches/hev-netaddr-result.patch` | Addresses that cannot be resolved, the same file as in UDP compatibility |

`ServerSettings` is a plain value type. It writes each text field as a single-quoted YAML scalar and doubles every apostrophe, comparing code units so that an apostrophe followed by a combining mark is found as well. Two configurations are equal only if their UTF-8 bytes are equal, because the engine and its clients compare bytes. It is `Codable` so that a caller can store it, but it knows nothing about files.

`ServerController` runs on the main actor. `apply(_:running:start:)` is its only input. `running` is the desired state, and `start` states that the caller passes on an explicit request; without it an idle controller stays idle. The controller keeps the desired configuration and the one that is running. If they differ it asks the engine to quit once, and it decides about the next start only after the engine call has returned and `finished(_:)` has run. Two calls therefore never overlap. The blocking call runs on the global utility queue and keeps the controller alive until it returns.

`run` tells other features which server is current: an identifier and the settings that were really passed to the engine, not the values being edited. It is nil from the moment a stop or a replacement is requested, and after a failure. State changes are published after they are complete, so an observer may call the controller from the notification.

The controller, the form values and the requested state belong to `Socks5App` and not to a view. iOS may discard the window of an application in the background and build a new one later; the new window shows the running server and can stop it. `Info.plist` allows a single window, so two windows never compete for the server. It also contains the text that iOS shows when it asks for access to the local network. The server needs that access to send UDP datagrams to its clients and to reach destinations in that network. TCP clients connect without it.

`hev-server-lifecycle.patch` adds one function. A quit request that arrives after the engine has returned would otherwise cancel the next start, so the controller calls `hev_socks5_server_prepare` before each one. From then on a quit request counts for the new server, even if it arrives before the engine has begun.

`hev-server-startup-stop.patch` closes three races:

- A stop before the start leaves worker threads waiting for a signal that never comes. The engine releases them when it finishes.
- A stop can be delivered before a worker waits for its first connection. The worker checks for it before it waits.
- Workers share class tables that are filled on first use without a lock. They are filled before the first worker thread starts.

`hev-server-signals.patch` turns off one switch in the Makefile of the engine. With it, upstream replaces the handlers of SIGSEGV and SIGBUS in the whole process while a server runs, to report a task that has overflowed its stack. That handler works only on the threads of the engine. On any other thread it crashes itself, so the crash of an unrelated part of the application would be recorded at the wrong place, and a handler that the application or its host had set would not be called. Without the switch both signals keep the handlers they had. A task that overflows its stack then ends the application like any other crash, without the message of the engine.

`hev-netaddr-result.patch` changes one comparison. Darwin reports an address that cannot be resolved with a positive number, which upstream takes for success and then reads a result that does not exist. A typing error in the listen address would end the whole application at the start. One in another address would end it when a client first needs that address, or leave a worker that answers nobody and does not stop. With the patch the start, the connection or the UDP association fails instead. UDP compatibility has the same patch, because each of the two features can be used without the other.

The patches leave credentials, sessions and relaying to the engine as it is upstream.

## Design rationale and resource cost

The controller takes the start request as an explicit parameter instead of deducing it from changed values. A comparison with the last failed configuration cannot tell a correction in progress from a finished one, and would open a server with half a password. With the parameter the rule can be read at each call.

The stop races are fixed in the engine because only the engine can close them. A delay or a retry in Swift would make them rare, not impossible, and an engine call that never returns would block every later start.

Validation refuses control characters and what the engine would misread, such as text that its fixed buffers would cut off, and leaves everything else to the engine. This keeps one place that knows whether an address is usable.

There is no timer, no polling and no work per connection or per packet. While a server runs, one thread of the utility queue is blocked in the engine and serves as its first worker. With the default listen address this worker serves all clients on iOS, for the reason that the shared baseline gives. The engine creates the other workers itself, and they have the default priority of the system. The patches add a few operations to each start and stop, and one check to each wait of the accepting task. The number of worker threads is the configured one.

## Verification contract

| Environment | State |
| --- | --- |
| Minimum system | iOS 17.2 |
| Target system | iPhone or iPad with iOS 27, installed through SideStore or run as a guest in LiveContainer |
| Build | Xcode 27.1 on GitHub Actions; the engine also with GCC on Linux |
| Executed | The configuration, the controller and the engine on macOS and Linux; the root, the form and the functional tests of upstream on Linux; the application in an iPhone 16 Simulator with iOS 27.2 |
| Not executed | The application on a device, in SideStore or in LiveContainer |

`Tests/ServerControl/run_checks.py` needs a Swift compiler and compiles the application's own sources. It checks the stored form and the generated text of the configuration with every limit, numbers with a sign or leading zeros, both one-sided credentials, apostrophes before combining marks, control characters, which are refused, and format characters, which are not. With a stand-in for the engine it checks the controller: all sequences of four intents during a run, completions that arrive late, refused and failed starts, replacement, Stop, the lifetime of the controller and the publication of each status.

On Linux the same command also runs the application's root and form. `Tests/ServerControl/UIHost.swift` stands in for the part of SwiftUI that they use: it evaluates the views, keeps their state and lets the test type and press buttons. This proves that each of the eleven inputs reaches the engine as its own option, that edits after a failed start do not start the server and that a new window keeps the running one. It proves nothing about layout or about iOS itself.

`Tests/ServerControl/native_checks.py --core CORE --out DIR` needs the built engine and a host with IPv6. It first runs the engine alone, its start and stop code (`hev-socks5-proxy.c`) and its name resolution (`hev-misc.c`) under address and undefined behavior sanitizers, with a quit request before the start, before the first wait, during the run and after the return. The right server must end, its clients must be closed, no descriptor and no listener may stay, and the process must keep its crash handlers during and after the run. A listen address whose resolution fails with a positive number, as on Darwin, must only fail its start. On Linux the sanitizer also reports memory that is never released; the test itself releases the one object that upstream loses, when only a username or only a password is set. The command also compares the values that the engine reads from the generated text with the entered ones.

It then links the controller with the engine and uses real clients on the loopback interface. A port in use and a refused replacement are tested, like the quit requests, with one, four and 64 workers. Exact credentials, twenty restarts on one port, Stop and replacement with unfinished, active and blocked clients, and completions that arrive late are tested with one and four.

`Tests/ServerControl/ServerControlUITests.swift` runs in the Simulator: the corrected configuration that stays stopped, Start and Stop in both orientations, IPv6 only, and a relaunch, which must restore the saved options and server or, in an application that saves nothing, show the defaults without a server. It accepts a server only when a SOCKS5 greeting is answered; otherwise the failure names what the greetings met and what the screen showed. The file also runs in applications that show the form in a tab.

## Operation and limitations

- Enter the settings, press Start and wait for Running. After an error, correct the settings and press Start again.
- Without the settings feature all values return to their defaults when the process ends, and no server starts by itself.
- The engine reports a failed start only as a number. The status text cannot say whether the listen address or the port was the reason.
- Stopping is cooperative. The state stays Stopping until the engine has returned, and a new server never starts before that. Clients that wait for a name delay it, because the engine still looks up their names one after another.
- SOCKS5 does not encrypt. The password field hides the password on the screen; the password and all proxied traffic cross the local network as the client sends them.
- Without credentials every device that reaches the port can use the server. The default listens on all interfaces.
- This feature does not keep the application running in the background. iOS can suspend it, and the server with it. iOS may close the listener meanwhile; the status then still says Running, and only Stop and Start open it again.
- iOS asks for access to the local network when the server first sends something to an address there, and only while the application is in front. Behind another application or the lock screen it refuses without asking, until the question has been answered. An application cannot ask for the state of that permission.

## Related documents

- [Shared baseline](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/main/docs/main-baseline.md)
- [Build and verification](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/main/docs/build-and-validation.md)
- [Documentation rules](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/main/docs/documentation.md)
- [Governing principles](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/main/docs/top-level-principles.md)
