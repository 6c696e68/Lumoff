# Lumoff design

## Intent
Menu bar app that turns physical displays off and on while the Mac stays awake and usable over remote desktop (RustDesk, AnyDesk). Main case: a Mac mini with one external display.

## Name
Lumoff, from lumen and off. Short, says what the app does, does not suggest sleep or a laptop lid. On 2026-12-23 no exact match was found in App Store search, Homebrew casks, GitHub repository names or a web search. lumoff.com is registered by someone else. This is not a trademark search.
Rejected: Nox (NoxPlayer), Darkpane (close to BlackPane, an App Store screen cleaning app and also a GitHub tool that turns off the MacBook display), Unlit and Umbra (many apps), Moonlid (existing Mac tool), Wakeshade (free, but longer and less direct).

## Goals
- One switch per physical display in a menu bar panel, plus a global hotkey (Control Option Command D).
- Remote sessions keep a usable desktop when every physical display is off.
- The physical display always comes back: on quit, on crash, on failure.

## Non-goals (v1)
Brightness, resolution control, schedules, DDC, App Store distribution, Intel support.

## Approaches
1. Virtual display plus disabling the physical one. Chosen by the user. Works with any display; relies on private APIs.
2. DDC power off. Depends on the display and adapter; some displays ignore the wake command.
3. Black overlay or gamma. Backlight stays on.

## Spike result (2026-12-23, macOS 27.2.1, M4, DELL U2724DE)
CGVirtualDisplay became active and CGSConfigureDisplayEnabled disabled the only physical display (err 0). The virtual display became main at 2560x1440 HiDPI and screencapture still worked. Re-enabling was immediate, with the original 2560x1440 at 120 Hz mode. The physical display ID stayed the same. Behaviour of RustDesk and AnyDesk was not checked.

## Behaviour
- Turn off: if no other active display would remain, create the virtual display first and wait until it is active (5 s limit). If that fails, leave the physical display on and show an error.
- The virtual display copies the point size of the display it replaces, HiDPI when that display is HiDPI, at 60 Hz.
- Turn on: enable the physical display, wait until it is active (5 s limit), then release the virtual display. If it does not come back, keep the virtual display and show an error.
- Hotkey and lumoff://toggle: if any display is off, turn all on; otherwise turn all off.
- lumoff://on and lumoff://off do the same explicitly, so `open lumoff://on` over SSH is a rescue path.
- While any display is off, hold power assertions against idle system sleep and idle display sleep.
- If a disabled display becomes active by itself or is unplugged, state follows reality. If no usable display remains, everything is turned on.
- Quit turns every display on before exiting.
- Only one copy works at a time. A copy started later passes its lumoff:// command to the first one and exits.
- The placeholder display macOS adds while no display is left is never listed.

## Restore guard
Before the first disable the app starts its own executable with `--guard` and a stdin pipe. It writes one line with the full set of disabled display IDs before each change. At EOF (quit, crash, kill -9) the guard re-enables the last set, retrying for 10 s, then exits. If the guard cannot start, no display is turned off.

## Look
SwiftUI MenuBarExtra in window style: display rows with switches, a hotkey hint, launch at login, quit. System colours, light and dark. Vietnamese and English, following the system language.
Mark: a front-view monitor whose screen holds one big on/off switch, because the panel has one switch per physical display. It replaces the pull-chain mark, which the user rejected as hard to see and not describing the app. No moon or power symbol. App icon: Liquid Glass, chosen by the user, as the Icon Composer document Lumoff/AppIcon.icon with three glass layers: monitor with stand, green switch track, white knob. macOS renders the glass and the default, dark, clear and tinted appearances; in dark, clear and tinted the monitor is light and the track is dark so the layers stay apart. Menu bar: two monochrome 22 x 18 pt template glyphs drawn by scripts/make-icon.swift: filled screen with the knob at the right when all displays are on; outlined screen with the knob at the left when any is off.

## Technology
Swift, SwiftUI, macOS 14 or later, arm64, no sandbox, no third-party dependencies. Lumoff.xcodeproj is the project source. Bundle ID app.lumoff.mac. Developer ID signing and optional notarization.
