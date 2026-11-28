# Salem

A native, simple and stable music player for iOS, built for large local libraries and organized around playlists.

> **Status:** scaffolding done (Phase 0): the app builds and launches, with no features yet. See [docs/plan.md](docs/plan.md).

## Goals

- Play FLAC and M4A (ALAC/AAC) in the background, with lock screen and Control Center controls, reading embedded tags and covers.
- Sync selected folders from a WebDAV server you control to the device, incrementally. Playback is always from the local copy.
- Playlists based on folders, or custom ones, each with its own playback rules.
- A correct shuffle: every shuffle + repeat cycle gets a fresh order, and a new cycle never starts with the track that just played.
- Queue and position survive app restarts, including launches from CarPlay.
- CarPlay: browse playlists and albums, Now Playing, shuffle and repeat.
- Later: ReplayGain volume normalization, high-resolution covers from the Cover Art Archive, more sync backends (SMB, ...).

## Principles

- Native frameworks first: SwiftUI, AVFoundation, MediaPlayer, CarPlay.
- Few dependencies, all compatible with an MIT app on the App Store.
- No backend. Everything runs on the device.

## Requirements

- iOS 27 or later
- Xcode 27 or later and [XcodeGen](https://github.com/yonaskolb/XcodeGen)

## Building

The Xcode project is generated from `project.yml` and is not committed, so you never need the Xcode GUI.

```sh
brew install xcodegen xcode-build-server

# Generate Salem.xcodeproj (again after editing project.yml or adding files to Salem/)
xcodegen

# Package tests on macOS, no simulator
swift test --package-path Packages/SalemKit

# Build, then run on the simulator (`simctl boot` complains harmlessly if it is already booted)
xcodebuild build -project Salem.xcodeproj -scheme Salem -destination 'platform=iOS Simulator,name=iPhone 18 Pro' -derivedDataPath build
xcrun simctl boot 'iPhone 18 Pro'
open -a Simulator
xcrun simctl install booted build/Build/Products/Debug-iphonesimulator/Salem.app
xcrun simctl launch booted me.bincat.salem
```

More commands (tests on the simulator, formatting) are in [AGENTS.md](AGENTS.md#commands).

### Signing for a device

Simulator builds need no signing setup. For a device, create `Config/Local.xcconfig` (gitignored) with your team ID, and your own bundle ID unless you are the maintainer:

```
DEVELOPMENT_TEAM = ABCDE12345
PRODUCT_BUNDLE_IDENTIFIER = com.example.salem
```

Then sign in once in Xcode under *Settings > Accounts*, so `xcodebuild -allowProvisioningUpdates` can manage profiles.

### Editor setup (VS Code)

Install the recommended Swift extension. SourceKit-LSP understands `Packages/SalemKit` on its own; for the app target it needs xcode-build-server. After the first `xcodebuild build`:

```sh
xcode-build-server config -project Salem.xcodeproj -scheme Salem --build_root $PWD/build
mv buildServer.json Salem/
```

Then run *Swift: Restart LSP Server*. The file must live in `Salem/`: at the repo root it would also claim the package's files, and `Package.swift` and the tests would show "No such module" errors. Completions for the app come from the last build, so build again after adding files or modules.

## Contributing

Agents and humans: read [AGENTS.md](AGENTS.md) first. It holds the conventions, commands and decision log.

## License

[MIT](LICENSE). Third-party licenses will be listed in `THIRD_PARTY_NOTICES.md`.
