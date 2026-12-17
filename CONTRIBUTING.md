# Contributing to AtoBar

Thanks for helping. AtoBar is maintained by one person, so a little coordination goes a
long way.

## Before you start

- **Bugs:** open an issue with the bug form. Include your AtoBar version, macOS version
  and Mac model; sensor and fan problems often depend on the exact chip.
- **Features:** open an issue first and wait for a reply before writing code. Pull
  requests for features nobody discussed may be closed, even good ones.
- **Translations and typo fixes:** send a pull request directly.
- **Security problems:** follow [SECURITY.md](SECURITY.md), not the public issue tracker.

## Development

Requires macOS 13.5 or later and Xcode 15.3 or later (Swift 5.10).

```bash
swift build
swift test
swift run AtoBar
```

`./Scripts/build-app.sh` builds a real `.app` bundle in `dist/`. Hardware tests that need
real sensors run with `ATOBAR_HW_TESTS=1 swift test`.

The code is split into SwiftPM targets: `AtoCore` (samplers, history, processes),
`SMCKit`, `SettingsKit`, `TimeWeatherKit`, `RulesKit`, `MenubarKit` and `MenuUI`, with the
app in `Sources/AtoBar` and the AtoBar helper in `Sources/AtoFanControl`. Logic that can be
tested lives outside the UI targets and has tests in `Tests/AtoCoreTests`.

## Pull requests

- Keep each pull request to one change, and add or update tests for logic changes.
- Make sure `swift test` passes.
- New UI text needs a Vietnamese entry too; `python3 Scripts/check-strings.py` lists what
  is missing. If you cannot translate it, say so in the pull request.

## Translations

English text in the code is the key. Each language lives in
`Bundle/Localization/<code>.lproj/Localizable.strings`. To add a language, copy the
`vi.lproj` folder, rename it with the language code, translate the right-hand side of each
line, add the code to `CFBundleLocalizations` in `Bundle/Info.plist`, and add a case for
it to `AppLanguage` in `Sources/SettingsKit/Localization.swift` so it shows in the
Language picker. If the Swift part is new to you, send just the translated file and say so.

## License

By contributing, you agree that your contribution is licensed under the
[GNU GPLv3](LICENSE).
