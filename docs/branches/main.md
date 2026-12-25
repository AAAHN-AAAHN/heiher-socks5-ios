# Shared application and native engine baseline

## Purpose and scope

The main branch holds the two original projects that every feature starts from: the SwiftUI application [heiher/socks5-ios](https://github.com/heiher/socks5-ios) and the C engine [heiher/hev-socks5-server](https://github.com/heiher/hev-socks5-server). The application source, Xcode project and license are byte-identical to the original. The engine is used at the exact commits recorded in `Build/upstream.json`, without a patch. Main adds only the shared build and verification tools and their documents, never a user feature.

The product for daily use is the integrated release, which combines six features. Main is the reference they are compared with.

| Branch | Responsibility | Parent |
| --- | --- | --- |
| `feature/udp-compat` | UDP relay behavior of the engine for every client | `main` |
| `feature/traffic-statistics` | Metering of socket traffic and the Statistics screen | `feature/udp-compat` |
| `feature/background` | Continuous location, silent audio and Periodic UDP Echo | `feature/udp-compat` |
| `feature/server-control` | Server settings, validation, start, stop and native lifecycle | `main` |
| `feature/settings-persistence` | Saving, restoring, importing and exporting the settings | `feature/server-control` |
| `feature/app-icon` | App icon | `main` |
| `release/integrated` | Combination of all features and the product | all six features |

## Functional behavior

The application shows one screen with the engine's settings: workers, listen address and port, UDP listen address and port, outgoing IPv4 and IPv6 bind addresses, bind interface, one username and password, and an IPv6-only switch. Start runs the engine on a background queue until Stop. The values are not saved.

The engine supports IPv4 and IPv6, the SOCKS5 `CONNECT` and `UDP ASSOCIATE` commands, the extended UDP-in-TCP command, and optional username and password authentication. Domain destinations use addresses of any family, because the application does not set the engine's option for one. Toward a destination, forwarding continues after a single datagram cannot be resolved or sent. Behavior that a feature changes is described in that feature's document.

## Implementation and ownership

`Build/upstream.json` pins the original application commit and the engine commit with its three submodules. `HevSocks5Server.xcframework` is built from these engine sources without patches; `Build/baseline-framework.json` records the commit that built it, the Xcode and SDK versions and the hash of every file.

A change belongs to the branch that owns the behavior and reaches other branches only by merging. The one exception is a native patch that two branches need although neither inherits from the other: both hold the same file. Each branch records its parents in `docs/documentation.json` and declares in `Build/features.json` its native patches in order, the files it adds or changes, its checks and its UI tests. The tools in `Build` read this data. They are owned by main and identical in every branch.

Children contain the documents of their parents unchanged. The README of a parent is kept under docs/branches, and the original application README under `docs/upstream`.

## Design rationale and resource cost

One unmodified baseline makes every custom change visible as a difference and allows an engine update to start in one place. Exact commits keep a build from depending on what a remote branch happens to contain. Building the framework from the pinned sources keeps application and engine consistent; the binary shipped with the original application is not used.

Main adds nothing to the running application: no timer, thread, allocation or network access.

## Verification contract

| Environment | State |
| --- | --- |
| Minimum system | iOS 17.2, set in the Xcode project |
| Target system | iPhone or iPad with iOS 27, installed through SideStore or run as a guest in LiveContainer |
| Build | Xcode 27.1 and its iOS SDK on GitHub Actions; the engine also with GCC on Linux |
| Executed | The unpatched engine on macOS and Linux with a real TCP connection through SOCKS5, and on Linux with all of its authors' functional tests |
| Not executed | The application on a device, in SideStore or in LiveContainer |

The checks compare every inherited file with its owner, the engine with its pinned commits and the framework with its record. They then build the engine, run its own functional tests, open a real SOCKS5 connection through it, build the framework for every Apple platform of the original and archive the application. The [build and verification guide](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/main/docs/build-and-validation.md) describes the stages and what each result proves.

## Operation and limitations

Limits of the original that main keeps:

- The screen places the credentials in a quoted configuration text without escaping. A username or password with an apostrophe does not work here or in a feature without server control.
- The engine does not handle a Stop correctly that arrives before it has started. With more than one worker, which is the default, the engine then accepts connections without answering them. Another Stop usually ends it, but every later start has the same fault until the application is restarted.
- The engine fills its class tables without a lock when the first connection arrives. If two workers receive the first two connections at the same moment, the whole process can end. Server control fills the tables before the workers start.
- Every worker listens on a socket of its own and leaves it to the system to share out the connections. Linux does so. The published source of the Darwin kernel always selects the same socket, so on iOS one worker serves all clients, and more workers do not make the server faster. This follows from the source; it has not been measured on a device.
- On iOS an address in the settings that cannot be resolved causes a memory fault, because the engine does not recognize the positive error numbers of Darwin. A wrong listen address ends the application at the start. A wrong bind or UDP listen address ends it when a client first needs the address, or leaves a worker that answers nobody, keeps a processor core busy and does not stop. UDP compatibility and server control correct this.
- UDP over iOS sockets has the limits that UDP compatibility corrects, among them connected sockets with destination port 0 and datagrams above 1,500 bytes.
- The engine keeps running only while iOS lets the application run. Background keep-alive belongs to its own feature.

Do not link a feature with the framework of main when its application source uses functions of a patched engine; the build tools always link the framework built from the declared patches.

## Related documents

- [Build and verification](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/main/docs/build-and-validation.md)
- [Documentation rules](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/main/docs/documentation.md)
- [Documentation map](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/main/docs/README.md)
- [Original application README](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/main/docs/upstream/README.md)
- [Governing principles](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/main/docs/top-level-principles.md)
