# Divit

Divit is a handwritten notes app for iPad. iPhone and Mac are off for now ([#21](https://github.com/povlabs/divit/issues/21)): keep their code, but don't build new work for them. It is based on [OwlLuna](https://github.com/owaisazmal/OwlLuna) by Owais Khan (MIT), and internal names still say OwlLuna.

## Parts

- `OwlLuna/`: the app. The folder list is in [README.md](README.md#architecture).
- `OwlLunaWidgets/`: widgets and Control Center buttons.
- `Shared/`: code the app and the widgets share.
- `OwlLunaTests/`, `OwlLunaUITests/`: unit tests and UI tests.
- `Config/`: signing, Info.plist files and entitlements.

Read [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) before you change how the editor or storage works, and [docs/DESIGN.md](docs/DESIGN.md) before you change the look.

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

## Code and tests

- Swift and SwiftUI, with UIKit where PencilKit needs it (`Canvas/`). Apple frameworks only.
- Match the code around you: small types, clear names, few comments.
- Xcode's folders are synchronised, so a new file only has to be in the right folder.
- The app collects nothing. No analytics, tracking, ads, or network calls that send what people write.
- GitHub's Macs are slow. In tests, wait for what you need (`waitUntil`, `waitForExistence`, `wait(for:until:)`), not for a fixed time. Press a button after typing with `tapWhenStill()`. Hold a drag for two seconds before a drop.
- A rename or a wording change needs no new tests. Give its pull request the label `skip-app-tests`.

## Records

`.kalfa/kalfa.toml` names the folders for decisions, glossary and patterns.
