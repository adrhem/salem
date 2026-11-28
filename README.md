# Salem

A native, simple and stable music player for iOS, built for large local libraries and organized around playlists.

> **Status:** planning. Nothing to install yet. See [docs/plan.md](docs/plan.md).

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

Instructions will land here once the project scaffolding exists.

## Contributing

Agents and humans: read [AGENTS.md](AGENTS.md) first. It holds the conventions, commands and decision log.

## License

[MIT](LICENSE). Third-party licenses will be listed in `THIRD_PARTY_NOTICES.md`.
