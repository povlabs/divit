# Divit

A handwritten notes app for iPad and Apple Pencil. iPhone and Mac are off for now ([#21](https://github.com/povlabs/divit/issues/21)).

Divit is a fork of [OwlLuna](https://github.com/owaisazmal/OwlLuna) by Owais Khan. Folders, targets and types in the code still say OwlLuna, so fixes from there are easy to bring in.

## Build

You need Xcode 27 or later. The app runs on iPadOS 18 or later.

1. Copy the signing settings, which Git ignores:

   ```bash
   cp Config/Signing.local.xcconfig.example Config/Signing.local.xcconfig
   ```

2. Put your Apple team ID in that file. To sign with your own account, also set a bundle ID prefix you own. A free account can't sign iCloud: uncomment the two entitlement lines and sync shows as unavailable.
3. Open `OwlLuna.xcodeproj`, pick your iPad and run.

Only the Apple Pencil draws at first. **⋯ › Draw With › Pencil and Finger** lets a finger draw too.

## Checks

GitHub builds and tests every pull request into `main` that changes the app. One that changes only docs skips both. Add the label `skip-app-tests` for a rename or a wording change: it is built, but not tested. If the run has already started, run it again after adding the label.

The full suite, with the UI tests and the accessibility audits, runs every Saturday, or by hand from the CI workflow.

## Architecture

```
OwlLuna/
├── App/          Entry point, launch, shortcuts, test-only seeds and probes
├── Launch/       The launch splash
├── Models/       Manifest types, pages, covers, paper, tools
├── Storage/      Notebook packages, manifest codec, SwiftData library index
├── Canvas/       Page stack (one PencilKit canvas per visible page), page items, rendering
├── Editor/       NotebookDocument (model, undo, autosave), editor chrome, navigator, recorder
├── Library/      Library views, covers, new-notebook sheet, library store
├── Study/        Flashcards, review and the study guide
├── Design/       Colour tokens, typography, shared controls, cover renderer
├── Services/     Export, backup, iCloud sync, recognition, scanning, locks, Spotlight
├── Settings/     Settings and acknowledgements
└── Resources/    Fonts and licences, privacy manifest, string catalogs
OwlLunaWidgets/   Widgets and Control Center buttons
Shared/           Code shared by the app and the widgets
```

- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md): how the editor, storage and sync work.
- [docs/DESIGN.md](docs/DESIGN.md): the visual system.
- [docs/DEVICE-CHECKS.md](docs/DEVICE-CHECKS.md): checks to do by hand on a real device.

## License

Divit's own work is © POV Labs, all rights reserved: see [LICENSE](LICENSE). The parts that come from OwlLuna stay under the [MIT License](LICENSE-OwlLuna). The repository is public to read and takes no outside contributions.
