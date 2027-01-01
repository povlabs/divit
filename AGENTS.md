# Divit

Divit is a handwritten notes app for iPad, and it also runs on iPhone and Mac. It is based on [OwlLuna](https://github.com/owaisazmal/OwlLuna) by Owais Khan (MIT), and internal names still say OwlLuna.

## Parts

- `OwlLuna/`: the app. The folder list is in [README.md](README.md#architecture).
- `OwlLunaWidgets/`: widgets and Control Center buttons.
- `Shared/`: code the app and the widgets share.
- `OwlLunaTests/`, `OwlLunaUITests/`: unit tests and UI tests.
- `Config/`: signing, Info.plist files and entitlements.
- `website/`: the site inherited from OwlLuna. Issue #9 decides its future.

Read [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) before you change how the editor or storage works, [docs/DESIGN.md](docs/DESIGN.md) before you change the look, and [CONTRIBUTING.md](CONTRIBUTING.md) for code and test style.

## Checks

- Builds and tests run on GitHub Actions (`.github/workflows/ci.yml`).
- **Agents must not build or test the app on a person's Mac.** Do not run `xcodebuild`, `swift build`, `swift test` or a simulator there, unless that person asks for it in the current chat. Read the code with care instead, and let GitHub run the tests.
- The only local check is the secret scan in `.cirak.toml`.
- CI treats warnings as errors.

## Rules

- Keep the internal names (`OwlLuna` folders, targets and types), so fixes from upstream still merge easily. Change only what users see and the identifiers Divit ships with.
- Divit's own work is all rights reserved (`LICENSE`). OwlLuna's parts stay MIT. Never change `LICENSE-OwlLuna`, and ship its text with the app.
- The repo is public. Never commit keys, tokens or signing files. Personal signing settings go in `Config/Signing.local.xcconfig`, which Git ignores.
- Never push to `upstream`.

## Records

`.kalfa/kalfa.toml` names the folders for decisions, glossary and patterns.
