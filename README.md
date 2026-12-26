# Durable settings, restoration and JSON transfer

## Purpose and scope

This feature keeps every setting of the application, the running state of the server and the last tab in one JSON file. It saves without being asked, applies the file at the next launch, and exports and imports the same JSON as a backup.

It consists of the document, the store that reads and writes it, the Settings tab, and an application with the tabs Server and Settings. Configuration rules and the running server come from server control, which stays unchanged and knows nothing about files. The document also holds the Background switches and the Periodic UDP Echo settings, so that one file serves every composition of the application. This branch keeps those values but does not run the services; the integrated application does. Traffic statistics and error messages are not settings and are not saved.

## Functional behavior

### What is saved

| Part of the file | Content | Value of a first launch |
| --- | --- | --- |
| `server` | All eleven options of the Server tab | The defaults of server control |
| `serverRunning` | The last choice of Start or Stop | Stop |
| `background` | Continuous location, silent audio, and On or Off, destinations and period of Periodic UDP Echo | All Off, `1.1.1.1`, `1000` |
| `selectedTab` | Statistics, Server, Background or Settings | Statistics |
| `version` | The number 1 | |

Texts are saved exactly as typed, also unfinished ones. A saved Statistics or Background tab opens the Server tab in this branch and stays in the file until another tab is chosen.

### Launch

The application reads the file before it applies anything. A saved Start then starts the server once with the saved options, also if the application had been ended by force; a saved Stop leaves it stopped. The last tab opens again. If the restored server fails, it waits for the Start button, the next launch or an import, like every failed server. A new window of the running application shows the current state and starts nothing.

### Until the saved settings are known

While the file is being read, both tabs say so, and the server options, Start, Stop and Export are disabled. The same holds if the file exists but cannot be read or is not a valid document. The screen shows defaults then, and one edit would save them over the real values. Both tabs show the reason and what to do:

- The application reads the file again whenever it becomes active, and on Retry Loading in the Settings tab, but not while an import runs.
- Importing a valid file replaces a damaged one.

The application never changes a file that it could not read. A file without access cannot be replaced by an import either, because no copy of it could be kept; it needs access again. A missing file is not an error but a first launch. The two Background switches of versions without the file are then taken from the preferences and deleted there after the first successful save.

### Changes

A change takes effect at once and is saved in the background. A failed save does not undo it: the reason appears on both tabs, and Retry Save, the next change or the next choice of the same value saves again. Stop therefore works with a full or slow storage. Stop changes the running state only; the Background switches keep their values.

### Export and import

Export writes the current values through the system dialog to a JSON file, `Socks5-settings` by default. It contains the password in plain text, which the Settings tab states.

Import reads the whole file and checks it before anything changes: every key, every type, the version, and a server configuration that passes the checks of a start. Then it saves and applies the complete document, and starts, replaces or stops the server as the document says. If iOS has discarded the window meanwhile, the document is applied when the next one opens. A refused file changes nothing, and an alert gives the reason. Unfinished server options can be saved and exported, but not imported.

An import can take a while, for example if the file has to be downloaded. The Settings tab shows it. Opening another tab meanwhile does not disturb it, and the opened tab stays. Any other change is newer than the import and wins: the import is cancelled and has to be repeated. Of several imports the last one counts.

An alert on the open tab says that the last chosen file was not imported and why, whether it was refused, could not be read or was cancelled by a change. It also appears if another file dialog was opened and closed meanwhile, if another operation failed too, or if iOS has rebuilt the window. It waits until no dialog is open. A delayed file-picker result cannot replace settings already imported through a newer picker or report an older error, even across windows. An accepted choice is registered synchronously before its asynchronous file work, so a later Off supersedes it. An older export, retry or import never covers a newer file operation.

A document without Echo settings gets their defaults, Off. Echo settings with a missing or wrong field refuse the document. Unknown keys are ignored, and there is no size limit.

## Implementation and ownership

| Part | Responsibility |
| --- | --- |
| `Socks5/Settings/AppSettings.swift` | The document, its version and its JSON form |
| `Socks5/Settings/SettingsStore.swift` | Current values, file access, order of saves and imports |
| `Socks5/Settings/SettingsView.swift` | The Settings tab, the notice above the server form and the alert of file operations |
| `Socks5/AppRoot.swift` | Tabs, and the connection between the store and the server |
| `Socks5/Socks5App.swift` | Lifetime of the store, the server and the last applied Start or Stop |

`SettingsStore` runs on the main actor and is the only owner of the values. Views change them through `binding(_:)` and `set(_:_:)`. All file work runs on one serial queue, one operation at a time: loading, a save, or an import. While a save runs, only the latest values wait behind it. The end of a save updates what is known to be on the disk and never the current values.

`loadState` is loading, ready or failed. Until it is ready, `lockReason` is the text that a view shows with its locked inputs, and `set(_:_:)` accepts only switches and the tab, because On, Off and a tab mean the same whatever the file contains. They are merged into the loaded values. Texts and groups of values are refused, since they would carry the defaults from the screen. `retryLoad()` leaves the failed state, and so does a successful import; `canRetryLoad` says whether the file may be read again now.

Every accepted choice, load and import gets a new number, and `change` names its number and its origin: a person, the file, or an import. `serverRunningChange` is the mark of the last choice of Start or Stop, which an edit of another field does not replace. The root compares it with the last one it has applied. A new mark from the file or from an import is a request to start, an edit is not; server control needs exactly this distinction.

An import copies the present file, replaces it atomically and only then publishes the new values. If a newer choice has been made by then, the copy is renamed back. If even that fails, the copy stays beside the file, the error is shown, and the next save writes the current values. While the saved settings are not known, nothing is saved, and then only another import can replace the file, because it may hold the refused values. A copy that an interrupted import or a failed deletion leaves is deleted at the next launch, once the settings file has been read.

The store keeps `importFailure`, the reason for a failed import, until its alert has been closed, because an import can outlive the window in which the file was chosen. `SettingsDialogs` holds the open dialogs of the Settings tab and the other messages. It belongs to the root, whose `settingsAlert(_:_:)` shows one reason after the other.

The file is `Application Support/Socks5/settings.json` in the folder of the application. It is replaced atomically and protected until the device has been unlocked once after a restart. The store, the server and the last applied choice belong to `Socks5App`, because iOS can discard and rebuild the window while the application keeps running.

## Design rationale and resource cost

One file with one owner makes a backup complete and rules out a mixture of old and new values. The document is small, so each save writes all of it; this avoids partial updates and their repair.

Inputs are locked, not merged, while the saved values are unknown. A text field shows a default at that time, so nobody can tell which part of an edited text was meant for the saved value. An unreadable file is kept because it can become readable again, whereas defaults written over it cannot be undone.

An import must contain a server configuration that passes the checks of a start, although a saved draft need not: a faulty file would otherwise replace a working configuration.

SwiftUI presents one dialog at a time and keeps an alert that is requested at the moment a file dialog closes, so an alert needs no pause after one. iOS 27 writes `false` twice when an alert closes, some milliseconds apart. The second time, the code of a custom `Binding` reads the dialogs of the open alert and brings it back when it writes. The alert is therefore bound to a stored value, and the next one waits a second, because the second `false` would close it unread.

There is no repeating timer and no automatic repetition of failed saves, and choosing the present value again writes nothing unless the last save failed. Changes during a slow save cost no further writes than the one with the latest values. Memory use follows the size of the document.

## Verification contract

| Environment | State |
| --- | --- |
| Minimum system | iOS 17.2 |
| Target system | iPhone or iPad with iOS 27, installed through SideStore or run as a guest in LiveContainer |
| Build | Xcode 27.1 on GitHub Actions; the engine also with GCC on Linux |
| Executed | The document and the store on macOS and Linux; the root and both tabs, also with the engine, on Linux; the application in an iPhone 16 Simulator with iOS 27.2 |
| Not executed | The application on a device, in SideStore or in LiveContainer; the transfer of a file through a cloud provider; a device before its first unlock |

`Tests/Settings/run_checks.py` compiles the application's own sources and works with real files.

- The document: every value and tab byte for byte, refused documents, Echo defaults, large documents.
- The store: first launch, every edit across a new store, slow and failing saves, refused imports, choices during an import, several imports, a tab change during an import, on Linux also a provider that does not answer, edits before loading and after a failed load, files without access, copies left behind, observers that react with a choice, and a long sequence of edits, imports and launches. One stand-in decides when a file operation runs and whether it fails.
- On Linux, the application's root and both tabs on the SwiftUI stand-in of server control, which `Tests/Settings/SettingsUIHost.swift` extends by tabs, alerts and file dialogs: restored Start and Stop, every server option, failed starts, new windows, imports, locked inputs and their recovery, messages of file operations, including a delayed successful or failed picker completion after a newer import, a discarded window's picker, and a newer Off before the accepted file choice begins its disk work.

`Tests/Settings/native_checks.py --core CORE --out DIR` runs the same application with the built engine on a Linux host with IPv6. Real clients log in while it imports, edits, starts, stops and restarts, with one and four workers.

`Tests/Settings/SettingsPersistenceUITests.swift` runs in the Simulator: Start, Stop, options and tab across new processes, a refused start that returns refused, an unreadable file with its locked screens and recovery, a failing save whose alert opens once for each failure, and the system's file dialogs: leaving each of them, exporting a file, importing it again, and the alert for a damaged one. `Tests/Settings/verify_saved_file.py` then reads the settings file of the application. The same test also runs in applications with more tabs.

## Operation and limitations

- Nothing has to be saved by hand. If the application ends before a save has finished, the changes since the last finished one are missing.
- After "Settings could not be loaded", open the application again or use Retry Loading. If the file stays unusable, import an exported one. Without one, remove the application and install it again; this deletes the file and starts with the defaults.
- Removing the application removes the file. Export the settings before that, and before moving to another way of installation.
- The password is plain text in the saved file and in every export. In LiveContainer the saved file lies in the folder of the host application, within reach of the host and its other guests.
- An application version that does not know a key ignores it, and its next save drops the key. Settings of a newer version, such as Periodic UDP Echo, are therefore lost in an older one; export them before going back.
- A file provider that does not answer keeps an import waiting, and with it the save of a changed tab. Any other change takes effect at once, ends the import and its wait, and is saved.
- iOS does not launch the application by itself. Saved services resume when the application is opened.

## Related documents

- [Server control](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/feature/server-control/docs/features/server-control.md)
- [Build and verification](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/main/docs/build-and-validation.md)
- [Documentation rules](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/main/docs/documentation.md)
- [Governing principles](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/main/docs/top-level-principles.md)
