# Integrated application

## Purpose and scope

This branch is the complete application; its build has version 3.0.0, build 1. An iPhone or iPad that shares its connection through its hotspot serves other devices as a SOCKS5 server. The application shows the traffic of the server, keeps all settings and gives iOS reasons to let it run in the background.

It joins six features and changes none of them:

| Feature | Contribution |
| --- | --- |
| [UDP compatibility](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/feature/udp-compat/docs/features/udp-compatibility.md) | Nine patches for UDP in the native engine |
| [Traffic statistics](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/feature/traffic-statistics/docs/features/traffic-statistics.md) | The Statistics tab and four patches that count socket data |
| [Server control](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/feature/server-control/docs/features/server-control.md) | The Server tab and four patches for Start, Stop, the signals of a crash and addresses that cannot be resolved, the last of them also part of UDP compatibility |
| [Settings persistence](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/feature/settings-persistence/docs/features/settings-persistence.md) | The Settings tab and the file with all settings |
| [Background](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/feature/background/docs/features/background.md) | The Background tab with silent audio, location and Periodic UDP Echo, and one patch that reports the listener |
| [App icon](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/feature/app-icon/docs/features/app-icon.md) | The icon |

Those documents describe each feature. This one describes only what comes from their combination.

## Functional behavior

### Tabs and services

The tabs are Statistics, Server, Background and Settings. The last one opens again at the next launch, and opening a tab changes no service.

The server, silent audio, location and Echo each follow their own choice. Stop ends only the server, Off ends only its own service, and a failure of one leaves the others alone. Echo that is On waits while the server is stopped and goes on with the next run, at the times it already had.

iOS can discard the window while the application keeps running. All services belong to the application, so they go on, and a new window shows and controls them without starting anything again.

### Launch and import

One file holds the choices of all tabs. A launch applies it once: the server starts after a saved Start, and audio, location and Echo continue if they were On.

An import replaces the server, the Background choices and the tab together. Echo sends nothing to its old destinations any more once the new ones are shown.

While the file is being read or cannot be read, the server options, Start, Stop, the Echo inputs and Export are locked, because one edit could save defaults over the real values. Their tabs show the reason, and so does the Statistics tab, which the application opens if it cannot read the file. The switches of audio and location work at once and are merged into the file as soon as it can be read.

If a choice cannot be saved, it applies nevertheless, and the reason appears on the Server, Background and Settings tabs until a later save contains it.

### Echo in Statistics

Echo is a client of the server like any other, and its traffic is counted like that of any other. Its connection to the server has both ends in this application. They appear in one table for the address of the listener, a loopback address if the server listens at all addresses, in which In and Out are equal unless the system drops a datagram on the way. Each destination has its own table: In grows by one byte with each datagram, and Out by the bytes of its replies.

Statistics starts from zero with each run of the server. `Sent` on the Background tab starts from zero when Echo is switched on and in each new process.

## Implementation and ownership

| Part | Responsibility |
| --- | --- |
| `Socks5/Socks5App.swift` | Lifetime of the settings, all services and the last applied Start or Stop |
| `Socks5/AppRoot.swift` | The tabs, and the connections between the settings and the services |
| `Socks5.xcodeproj` | The sources of all features in one target |
| `Build/features.json` | All patches in one order, and every test |
| `Tests/Integration` | Tests of the combination |

Every other file is an identical copy from the branch that owns it. `Build/check.py inheritance` verifies that. Two features bring a server screen and an `Info.plist` of their own. `takes` in `Build/features.json` names the one used: `ContentView.swift` of server control, and `Info.plist` of Background, which contains both entries of server control.

The store of settings persistence is the only owner of saved values. Background opens neither its preferences nor its Echo file here; it receives loaded and imported values, and its choices go to the store. A choice of audio or location reaches its service first and the store afterwards, so that saving neither delays nor prevents it.

The root reacts to each change of the store in one step on the main actor. It gives the values to location, audio, Echo and the server, in this order, and then the present run of the server to Echo: its number, its credentials and a function that reads the address of the listener. Values that a service already has change nothing. Echo thus always uses the server that runs, never the options that are being edited.

A Start from the file or from an import is applied once, an edit is never a Start. The last applied choice is kept outside the window, so that a new window does not repeat it.

The engine counts its own sockets. The sockets of the Echo client are counted through `SocketIOWriter`, which the application hands to Echo.

## Design rationale and resource cost

The features meet in two small files. There is no further layer, timer, file or thread, and the cost is that of the features that are in use. No timer runs while the server is stopped, everything is Off and Statistics is not in front.

The patches need no changes for each other, so each of them stays in the branch that explains and tests it.

## Verification contract

| Environment | State |
| --- | --- |
| Minimum system | iOS 17.2 |
| Target system | iPhone or iPad with iOS 27, installed through SideStore or run as a guest in LiveContainer |
| Build | Xcode 27.1 on GitHub Actions; the engine also with GCC on Linux |
| Executed | The engine and the logic on macOS and Linux; the application with the engine on Linux, on stand-ins for the frameworks of Apple; the application in the Simulators of an iPhone 16 and an iPad (A16) with iOS 27.2 |
| Not executed | The application on a device, in SideStore or in LiveContainer; energy use |

The tests of all features run here again, with the combined sources and the engine that contains all patches. Those that need the root of the application run with the root of this branch. The ones of server control for a root without saved settings are replaced by those of settings persistence.

`Tests/Integration/check_app.py --core CORE --out DIR` needs a Linux host with IPv6. It compiles the sources of the complete application with stand-ins for Apple's frameworks and runs it with the built engine, real SOCKS5 clients and a receiver on UDP port 7:

- the tests of saved settings that need a root;
- every service switched on and off while the others run, a choice of audio or location first in its service and then in the store;
- each byte of Echo in Statistics, with and without credentials, over several runs of the server;
- the columns of a table for traffic in one direction, readings only while Statistics is in front, and speeds that begin anew with each visit;
- Echo to a server whose UDP address is IPv4 or IPv6;
- repeated imports that change the server and the destinations together;
- a discarded window, a new process, a file that cannot be read and a choice that cannot be saved.

It proves how the features work together, not what iOS does.

`Tests/Integration/IntegratedUITests.swift` runs in the Simulator: all tabs in both orientations, all services together and again in a new process, and the question for location. These tests run on an iPhone and on an iPad. On the iPad the test selects the nested tab control when it is present, not its enclosing button. The location test taps the switch once, handles the system permission alert, and verifies the on state and arriving updates afterwards. The iPhone also runs the application once under another bundle identifier, as after an installation that changes it.

## Operation and limitations

1. Connect the iPhone or iPad to its network or VPN and switch on its hotspot.
2. Start the server on the Server tab.
3. On the other device use the SOCKS5 server `172.20.10.1` with the port and the credentials of the Server tab. This is the address of an iPhone or iPad in its own hotspot.
4. Use UDP from the other device once while the application is in front, and allow the access to the local network that iOS asks for. TCP works without it.
5. If the server has to go on behind other applications or the lock screen, switch on what is needed on the Background tab.

Set UDP Listen Port to 0 if more than one UDP association can be open at a time, whether from several devices or from one. The document of UDP compatibility explains why.

The `ipa` stage of the build packs an unsigned IPA. SideStore signs it during the installation, LiveContainer runs it as a guest.

The limitations of the features apply here as well. In particular, nothing guarantees that iOS keeps the application running.

## Related documents

- [Shared baseline](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/main/docs/main-baseline.md)
- [Build and verification](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/main/docs/build-and-validation.md)
- [Documentation rules](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/main/docs/documentation.md)
- [Governing principles](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/main/docs/top-level-principles.md)
