<div align="center">

<img src="docs/images/icon.png" width="128" height="128" alt="Lumoff app icon: a monitor with an on/off switch">

# Lumoff

Turn your Mac's displays off and on from the menu bar while the Mac stays awake.

[![CI](https://github.com/6c696e68/Lumoff/actions/workflows/ci.yml/badge.svg)](https://github.com/6c696e68/Lumoff/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
![macOS 14+](https://img.shields.io/badge/macOS-14%2B-lightgrey.svg)

[Tiếng Việt](README.vi.md)

</div>

Lumoff turns physical displays off and on again while the Mac stays awake and usable over remote desktop. It is made for a Mac mini with one external display: when the last active display is turned off, Lumoff first creates a virtual display so a remote session still has a usable desktop, then disables the physical display.

## Features

- One switch per physical display, in a menu bar panel
- A global hotkey, Control Option Command D, for all displays
- `lumoff://` URL commands that also work over SSH
- A virtual display that keeps the desktop usable when every physical display is off
- A guard process that turns displays back on after a quit or crash
- English and Vietnamese interface
- No third-party dependencies

Lumoff has no Dock icon and no main window.

## Requirements

- macOS 14 or later on Apple silicon (arm64). Intel Macs are not supported.
- Xcode 26 or later, only to build from source, because the app icon is an Icon Composer document.
- No third-party dependencies. The app is not sandboxed and uses private CoreGraphics APIs.

## Install

1. Download the `.dmg` from the [latest release](https://github.com/6c696e68/Lumoff/releases/latest) and open it.
2. Drag Lumoff to the Applications folder.
3. Open Lumoff from Applications.

The download is signed with a Developer ID and notarized by Apple.

To build it from source instead:

```
git clone https://github.com/6c696e68/Lumoff.git
cd Lumoff
SIGN_IDENTITY=- scripts/release.sh
ditto dist/Lumoff.app /Applications/Lumoff.app
open /Applications/Lumoff.app
```

The menu bar glyph is a monitor with an on/off switch. When all displays are on, the screen is filled and the switch is at the right; when any display is off, the screen is an outline and the switch is at the left.

## Usage

Click the menu bar glyph to open the panel. The panel has:

- one switch per physical display; turning a switch off disables that display, turning it on enables it again
- a hint for the global hotkey
- Launch at login, which registers or unregisters the app with `SMAppService.mainApp`
- Quit Lumoff, which turns every display on before exiting

Behaviour:

- Turning off the last active display first creates a virtual display that copies the point size of the display it replaces, HiDPI when that display is HiDPI, at 60 Hz, and waits up to 5 seconds for it to become active. If the virtual display cannot be created or does not become active, the physical display stays on and the panel shows an error.
- Turning a display on enables it, waits up to 5 seconds for it to become active, and releases the virtual display only after the physical display is active. If the display does not come back, the virtual display is kept and the panel shows an error.
- While any display is off, Lumoff holds power assertions against idle system sleep and idle display sleep.
- If a disabled display becomes active by itself, the panel follows it. If no usable display remains, Lumoff turns everything on; when that cannot bring a display back, it creates a virtual display as a fallback and shows an error.
- A remove event for an off display cannot be told apart from Lumoff's own disable, so an unplugged off display keeps its row, its restore entry and its switch until it returns or is turned on again. If macOS refuses to turn it on, Lumoff retries, then shows an error. The row is cleared only when another physical display is usable; otherwise Lumoff keeps the row and the virtual display, so the display can be turned on again later.
- Turning displays off is refused, with an error in the panel, when Lumoff cannot register for display change notifications.
- Errors are shown in the panel. Overlapping commands (double hotkey, URL during a transition) are ignored, never interleaved.

## Hotkey

Control Option Command D turns all displays on when any display is off, and turns all displays off otherwise. The hotkey is registered with Carbon `RegisterEventHotKey` and needs no Accessibility permission. If registration fails, the panel shows an error.

## URL commands

The app registers the URL scheme `lumoff`:

```
open lumoff://toggle   # same as the hotkey
open lumoff://off      # turn every display off
open lumoff://on       # turn every display on
```

The URLs work over SSH too, which makes `lumoff://on` a rescue path:

```
ssh mac 'open lumoff://on'
```

Here `mac` is the SSH host name of the Mac that runs Lumoff.

## Restore after quit or crash

- Before the first disable, Lumoff starts its own executable with `--guard` and a stdin pipe. Before each disable it writes one line with the full set of disabled display IDs; after an enable is confirmed it writes the reduced set. If the guard cannot start, no display is turned off.
- At EOF (quit, crash, `kill -9`) the guard re-enables the last set it received, retrying for 10 seconds, then exits.
- Quit turns every display on before exiting, bounded by 5 seconds; the guard covers whatever is left.

## Limits

- Relies on private CoreGraphics APIs (`CGVirtualDisplay` and `CGSConfigureDisplayEnabled` resolved at runtime). A macOS update may break turning displays off or the virtual display.
- Not distributed on the App Store.
- RustDesk and AnyDesk have not been verified yet.
- macOS 14 or later, arm64 only. No brightness control, resolution control, schedules or DDC.

## Build

```
swift scripts/make-icon.swift
xcodebuild -project Lumoff.xcodeproj -scheme Lumoff -configuration Debug -destination 'platform=macOS,arch=arm64' -derivedDataPath build CODE_SIGN_IDENTITY=- build
```

`swift scripts/make-icon.swift` redraws the two menu bar glyphs with CoreGraphics and rewrites `Lumoff/Assets.xcassets`. The app icon is `Lumoff/AppIcon.icon`, a layered Liquid Glass icon; open it in Icon Composer to edit it.

## Test

```
xcodebuild -project Lumoff.xcodeproj -scheme Lumoff -configuration Debug -destination 'platform=macOS,arch=arm64' -derivedDataPath build CODE_SIGN_IDENTITY=- test
```

`LumoffTests` is a non-hosted unit test bundle that runs against a fake display system. The tests do not touch real displays and do not launch the app.

## Release

```
SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" scripts/release.sh
```

`SIGN_IDENTITY` is required. A value of `-` produces an ad-hoc signed build without notarization, for local testing:

```
SIGN_IDENTITY=- scripts/release.sh
```

Any other value is passed to `codesign` with the hardened runtime and a secure timestamp. The script builds Release, verifies the signature, checks that `get-task-allow` is absent and writes `dist/Lumoff.app` and `dist/Lumoff-0.1.0.dmg` (the name follows `MARKETING_VERSION` in `Lumoff.xcodeproj`).

The disk image is made by `scripts/make-dmg.sh` with [dmgbuild](https://github.com/dmgbuild/dmgbuild). It needs Python 3.11 or later and installs dmgbuild into `build/dmg-venv` on the first run.

To notarize, also set `NOTARY_PROFILE` to a keychain profile created with `xcrun notarytool store-credentials`:

```
SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" NOTARY_PROFILE=<profile> scripts/release.sh
```

With `NOTARY_PROFILE` set, the script notarizes and staples the app, then the disk image, with `xcrun notarytool submit --wait` and that keychain profile. No password is read or printed. Without `NOTARY_PROFILE`, the build is signed but not notarized and the script says so.

## Contributing

Bug reports and pull requests are welcome. Read [CONTRIBUTING.md](CONTRIBUTING.md) first, and follow the [Code of Conduct](CODE_OF_CONDUCT.md). Report security problems privately, as described in [SECURITY.md](SECURITY.md). Changes are listed in [CHANGELOG.md](CHANGELOG.md).

## License

Lumoff is available under the [MIT License](LICENSE).
