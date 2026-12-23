# Contributing to Lumoff

Thank you for helping. Bug reports, fixes, translations and documentation are all welcome.

## Report a bug or suggest a feature

Search the [existing issues](https://github.com/6c696e68/Lumoff/issues) first, then open a new one with the matching template. For a bug, include the macOS version, the Mac model and how the displays are connected: most problems depend on them.

Report security problems privately, as described in [SECURITY.md](SECURITY.md).

## Set up

You need a Mac with Apple silicon and Xcode 26 or later. There are no other dependencies.

```
git clone https://github.com/6c696e68/Lumoff.git
cd Lumoff
open Lumoff.xcodeproj
```

The build and test commands are in the [README](README.md#build).

## Make a change

1. Create a branch from `main`.
2. Keep the change to one topic.
3. Add or update a test in `LumoffTests` when the behaviour changes. The tests use a fake display system, so they never turn off a real display.
4. Run the tests.
5. Update the README when users will notice the change, and add a line under Unreleased in [CHANGELOG.md](CHANGELOG.md).
6. Open a pull request and fill in the template.

## Rules for display code

A mistake here can leave someone without a working screen, so these rules always apply:

- Never turn off the last usable display before the virtual display is active.
- Tell the guard process which displays will be off before turning them off.
- When a step fails, leave the display on and show an error.
- Test on real hardware before asking for review. Keep SSH access to the Mac, so `open lumoff://on` can bring the displays back.

## Where things are

| Path | Contents |
| --- | --- |
| `Lumoff/DisplayController.swift` | Display state, commands and error handling |
| `Lumoff/DisplaySystem.swift` | CoreGraphics calls, including the private APIs |
| `Lumoff/RestoreGuard.swift` | Guard process that restores displays |
| `Lumoff/MenuView.swift` | Menu bar panel |
| `Lumoff/Localizable.xcstrings` | English and Vietnamese text |
| `Lumoff/AppIcon.icon` | App icon, edited in Icon Composer |
| `LumoffTests` | Unit tests |

## License

By contributing, you agree that your work is available under the [MIT License](LICENSE).
