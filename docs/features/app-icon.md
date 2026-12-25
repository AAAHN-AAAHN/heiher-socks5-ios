# App icon

## Purpose and scope

This feature gives the application an icon that shows its function: a server between two devices, connected in a circle, with the internet above it. It changes only the icon image and its catalog entry. The application code, the project and the engine are those of main.

## Functional behavior

iOS shows the same icon on the home screen, in Settings and in the app switcher on iPhone and iPad. There is no alternate icon, no separate dark or tinted artwork and no setting. In the dark and tinted home screen styles, iOS derives the appearance from this image.

## Implementation and ownership

`Socks5/Assets.xcassets/AppIcon.appiconset/AppIcon.png` is a single opaque RGB image of 1,024 x 1,024 pixels, drawn at that size with smooth edges. `Contents.json` in the same folder declares it as the universal iOS icon. Xcode compiles it into the asset catalog and creates the smaller images; the project already selects the icon set by its name.

## Design rationale and resource cost

One full-size image is the format Xcode expects for current systems and needs no hand-made sizes. An opaque image without rounded corners avoids black edges, because iOS applies its own mask. The icon has no code and therefore no cost while the application runs.

## Verification contract

| Environment | State |
| --- | --- |
| Minimum system | iOS 17.2 |
| Target system | iPhone or iPad with iOS 27, installed through SideStore or run as a guest in LiveContainer |
| Build | Xcode 27.1 and its iOS SDK on GitHub Actions |
| Executed | Source check on Linux and macOS, compiled package, home screen of an iPhone 16 Simulator with iOS 27.2 |
| Not executed | The home screen of an iPad, and the application on a device, in SideStore or in LiveContainer |

`Tests/AppIcon/check_icon.py` decodes the complete image and rejects a wrong size or format, transparency, damaged data, extra catalog files and an image that only repeats the pixels of a smaller one. It cannot recognize a smoothed enlargement. `Tests/AppIcon/check_package.py` reads the archived application, requires the icon entries for iPhone and iPad, and compares the compiled images with the source artwork. `Tests/AppIcon/AppIconUITests.swift` finds the icon on the Simulator's home screen and keeps a screenshot.

## Operation and limitations

LiveContainer may show the icon of a guest with its own frame, and iOS or an installer may keep an old icon in a cache after an update. Neither is controlled by the application.

## Related documents

- [Shared baseline](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/main/docs/main-baseline.md)
- [Build and verification](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/main/docs/build-and-validation.md)
- [Documentation rules](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/main/docs/documentation.md)
- [Governing principles](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/main/docs/top-level-principles.md)
