# Build and verification

## Purpose and scope

One set of tools builds and verifies every branch. The tools contain no feature logic: a branch describes its composition as data, and each feature brings its own tests. This document explains the stages, how a branch declares its tests, and what a passed stage proves.

## Functional behavior

`Build/build.sh` runs the named stages. Without an argument it runs `checks`, and on macOS also `product`.

| Stage | Host | Work |
| --- | --- | --- |
| `checks` | macOS or Linux | Source, inheritance and documents; patches applied to the pinned engine; C format; upstream's own tests on Linux; engine tests; host tests; patches removed again |
| `product` | macOS | Patched `HevSocks5Server.xcframework`, SDK tests, iOS archive with version 3.0.0 build 1 and its content |
| `ipa` | macOS | Unsigned IPA, symbols, framework, source, history, build information and SHA-256 list from that archive |

An IPA is built only when `ipa` is named. `Build/ui_tests.py NAME` builds the application of the same commit in its Debug configuration with the framework of the `product` stage and runs one UI test file against it on a new Simulator.

The workflow `.github/workflows/verify-build.yml` runs `checks` on Ubuntu and macOS, `product` once, and every UI test as its own job, for each push to a branch of the structure. A manual run with the option `ipa` packages the IPA after all other jobs of the same commit have passed.

## Implementation and ownership

`Build/features.json` is the only file in `Build` that differs between branches:

| Key | Meaning |
| --- | --- |
| `name` | Name of the composition and of its result folder |
| `patches` | Native patches in application order, each with its engine repository and the upstream tests it `replaces` |
| `owns` | Path prefixes that the branch adds to or changes from its parents |
| `takes` | Files that several parents changed and the branch takes unchanged from the one named; absent if there are none |
| `checks` | Test commands with a name and a stage |
| `ui` | UI test files with an optional host fixture, final check, device and bundle identifier |

Checks belong to one of five stages: `source` (patched engine source), `native` (built engine, once with buffered and on Linux also with splice transfers), `host` (host compilers and the buffered engine), `apple` (macOS with the patched framework) and `package` (the archived application). A command receives the paths it needs through the placeholders `{core}`, `{mode}`, `{out}` and `{app}`. The final check of a UI test receives `{out}` and `{container}`, the data folder of the application.

`Build/check.py` verifies the source. Its inheritance check reads the real parent commits and determines for every file which branch provides it. A file that differs from its owner's version must be covered by `owns`. For a file that several parents changed, the branch declares a version of its own in `owns` or the unchanged version of one parent in `takes`. The patches, checks and UI tests of a parent must all be present in their order. The source check resolves the application target's sources to tracked relative paths, rejecting absent or duplicate build membership. No branch-specific hash or source text is stored in a tool.

`Tests/upstream_tests.py` runs the functional tests that the engine's authors ship with the pinned source on the patched engine. A patch that changes upstream behavior on purpose names the affected tests, and exactly those must fail. Any other difference from the original is therefore reported. A few of these tests can fail by chance on every engine, for example because they send a signal just before the server can handle it. If up to three other tests fail, each of them is repeated alone and has to pass three times in a row.

`Build/ui_tests.py` creates a new Simulator for a UI test file, an iPhone 16 unless the entry names another device, and compiles the file together with `Build/UITestSupport.swift`. That file holds what the UI tests share: waiting for a state, entering a text, taking a picture and asking the app's server for an answer. Stopped listeners must refuse a TCP connection; another socket error or an incorrect greeting is not proof of Stop. A new device keeps the machine busy for more than five minutes after its boot, so waiting for a state can take up to 90 seconds and a tap that got lost is repeated; how fast the application reacts is a matter of the host tests.

The engine is cloned at the pinned commit into a separate folder and must match it exactly before patches are applied and after they are removed. The application is built from a copy of the commit in which only the framework is replaced, so tracked files never change.

## Design rationale and resource cost

A single copy of the tools prevents branches from verifying different things under the same name. Tests stay with the feature they verify and run again in every branch that inherits the feature, because the combination is new even when the test is not.

UI tests are separate jobs so that each has a fresh device and its own time limit. A failing step prints the end of its log, and the logs of `checks`, `product` and the UI tests are kept as artifacts. Verification runs only on build machines; nothing of it is part of the application.

## Verification contract

| Evidence | Proves | Does not prove |
| --- | --- | --- |
| Source checks | The branch is what it declares and contains its parents | Any behavior |
| Engine and host tests | Behavior of the real engine or model with real sockets or controlled inputs | Behavior of iOS |
| Framework and archive | The engine compiles for every platform of the framework and links with the application for iOS; warnings are errors except in the YAML library | That it runs |
| Package check | Version, minimum system, permissions, resources and matching symbols of the archive | Installation |
| Simulator | The real application as a Debug build and its screens on an iPhone 16, those of the integrated release also on an iPad (A16), with the newest iOS 27 of the build machine, iOS 27.2 with Xcode 27.1 | Signing, SideStore, LiveContainer, hotspot, suspension, power use |
| Device | Only a recorded run on that device counts | Other installation methods or situations |

`Tests/build_contract.py` and `Tests/documentation_contract.py` feed the tools damaged repositories, patches, test results, documents and packages and require the intended rejection for each. `Tests/tcp_smoke.py` opens a real connection through the built engine, and `Tests/tcp_smoke_contract.py` shows that it notices wrong replies.

No result replaces another. A test that the host cannot run is reported as `NOT RUN`, never as passed. Runs on a device with SideStore or LiveContainer have not been executed by these tools.

## Operation and limitations

Use a clean clone with complete history. Python 3.12, a C compiler, Swift 6 and clang-format 18 are required. The engine tests need IPv6 on the loopback interface. On macOS, and for UDP port 7, they use `sudo -n` where the user has no right to add a loopback address or to open the port. On Linux, upstream's tests also need root or sudo, iproute2 and nftables. `product` needs Xcode 27. Results and logs are in the artifacts folder of the repository, intermediate files in its .build folder; both are ignored by Git. After a run that failed or was stopped, and after a change of the engine commits, delete `.build/core` first; the next run fetches the engine again.

```bash
bash Build/build.sh checks
bash Build/build.sh product
python3 Build/ui_tests.py NAME
bash Build/build.sh ipa
```

To update an original project, change its commits in `Build/upstream.json` on main. For the application also merge the new commit into main. For the engine build the framework there with the `product` stage and commit it with `Build/baseline-framework.json`, which lists the engine commits and the hash of every file. Then renew the documents and merge from parent to child in the order of the branch structure. A native patch may be dropped only when the original provides the same behavior.

A push run and a run that packages the IPA also require that the recorded parents are the current heads of the parent branches, so push a parent before or together with its children. Test limits are not raised to make a slow run pass; repeat the affected job instead.

A command that reports success while its process group still has children fails verification; the group is stopped. The UI runner preserves test summaries and distinct attachment filenames, reports a fixture or device cleanup failure, and preserves the original test failure if evidence extraction also fails. Each host fixture has its own process group; descendants still running after its process ends are stopped and fail verification, while an existing test failure remains primary.

The unsigned IPA is signed during installation. Its hash identifies the build output, not the installed application.

## Related documents

- [Shared baseline](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/main/docs/main-baseline.md)
- [Documentation rules](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/main/docs/documentation.md)
- [Governing principles](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/main/docs/top-level-principles.md)
