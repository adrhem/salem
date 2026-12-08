# Salem

A native, simple and stable music player for iOS, built for large local libraries and organized around playlists.

> **Status:** the MVP is done (Phases 0–4): local playback, the library and WebDAV sync. Phase 5 added custom playlists and Up Next. Phase 6 builds CarPlay: the system's Now Playing works in any car, and Salem's own CarPlay screens wait for Apple's CarPlay entitlement. Phase 7 added ReplayGain, Phase 8 shuffle by plays, Phase 9 a visualizer, and Phase 10 listening without downloading. Next: WAV, AIFF and MP3, embedded lyrics and Spanish; Subsonic servers; iPad, Mac and Apple Watch; then the release. See [docs/plan.md](docs/plan.md).

## What works today

- **Playback:** FLAC, ALAC and AAC in the background, with the lock screen, Control Center and headphone controls. FLAC is stored remuxed into MP4 (lossless, verified bit for bit), so seeks are sample-exact and albums play gapless. ReplayGain from tags computed upstream (e.g. by rsgain): album gain in order, track gain shuffled, and it only ever lowers the volume.
- **Library:** playlists (custom ones and folders added to them, the latest played first), albums and folders, each as a list or a grid of covers; search as you type across artists, albums, folders and songs, ignoring case and accents. Smooth with 20,000 tracks.
- **Playlists:** every folder (subfolders included, so an artist's folder plays every album) and every album is a playlist with its own rules: shuffle, repeat, and whether coming back resumes or starts a new cycle. New playlists start from defaults set in Settings. A folder that holds playlists can be hidden from Albums. Custom playlists are made in the app: add albums, folders or songs, reorder and remove them.
- **Sync:** add a WebDAV server, choose its folders, and Salem downloads them in the background and keeps them up to date: new and changed files are downloaded, deleted ones removed. A file in two folders is stored once. Pause a server, download on Wi-Fi only, and see progress and skipped files in Sources.
- **Queue:** a correct shuffle (every cycle a fresh order that never starts with the track just played), and each playlist's queue and position are remembered, across restarts too. Up Next shows what plays next in the cycle, to reorder, remove or play next.
- **Now Playing:** the format and quality beside the scrubber, AirPlay, Up Next, and Go to Album or Artist. Swipe the cover for an oscilloscope or a spectrum in sync with what you hear, styled in Settings; the playing mark in lists follows the music too.
- **CarPlay:** in the car's Now Playing, play, pause, previous, next, scrubbing, shuffle and repeat. Salem's own screens (Playlists, Recent and Albums tabs; Up Next in Now Playing) are built and need Apple's CarPlay entitlement to show.

## Goals

- Play FLAC and M4A (ALAC/AAC) in the background, with lock screen and Control Center controls, reading embedded tags and covers.
- Sync selected folders from a WebDAV server you control to the device, incrementally. Playback is always from the local copy.
- Playlists based on folders, or custom ones, each with its own playback rules.
- A correct shuffle: every shuffle + repeat cycle gets a fresh order, and a new cycle never starts with the track that just played.
- Queue and position survive app restarts, including launches from CarPlay.
- CarPlay: browse playlists, recently played and albums; Now Playing with shuffle, repeat and Up Next.
- Later: WAV, AIFF and MP3, embedded lyrics, Spanish, Subsonic servers (Navidrome and others), iPad, Mac and Apple Watch.

## Principles

- Native frameworks first: SwiftUI, AVFoundation, MediaPlayer, CarPlay.
- Few dependencies, all compatible with an MIT app on the App Store.
- No backend. Everything runs on the device.

## Requirements

- iOS 27 or later
- Xcode 27 or later and [XcodeGen](https://github.com/yonaskolb/XcodeGen)
- Xcode's Metal Toolchain, for the visualizer's shader: `make metal` (~800 MB, once)

## Building

The Xcode project is generated from `project.yml` and is not committed, so you never need the Xcode GUI. Day-to-day commands are `make` targets; they run in `/bin/sh`, so they work from any shell.

```sh
brew install xcodegen xcode-build-server

make          # list every target
make hooks    # once per clone: lint + test before every push
make test     # package tests on macOS, no simulator
make run      # generate the project, build, and launch on the iPhone 18 Pro simulator
make run SIM="iPhone 18 Pro Max"   # another simulator
make run-synthetic   # launch on a made-up 20,000-track library (no audio), to try the library at scale
```

The full list is in [AGENTS.md](AGENTS.md#commands); each target's raw command is in the [Makefile](Makefile).

CI ([.github/workflows/ci.yml](.github/workflows/ci.yml)) runs `make check` on every pull request to `main` and on every release; pull requests merge only when it passes.

### Getting music in

From a server: set one up with [docs/webdav-server.md](docs/webdav-server.md), then add it in Sources and choose the folders to sync.

By hand: Salem also reads music from its Documents folder, which is shared with your Mac and the Files app:

- **Simulator:** `make run` once, then `make sim-music MUSIC="/path/to/Some Album"` copies that folder in. Run it again for more folders.
- **Device:** in Finder, select the iPhone, open the *Files* tab and drag folders onto *Salem*. Or, on the iPhone, move them into *Files > On My iPhone > Salem*. From the command line: `make device` once, then `make device-music MUSIC="/path/to/Some Album"`.

Salem scans that folder on launch, whenever it returns to the foreground, and on pull to refresh (which also retries files that failed to import). The library mirrors it: deleting a file there removes the track. FLAC files are stored remuxed into MP4 (see [docs/plan.md](docs/plan.md), D2), so while the original stays in the folder they take twice their size. Neither copy goes into iCloud backups.

### CarPlay

Xcode 27's DeviceHub shows no CarPlay window for a simulator. To see Salem in the car's Now Playing, connect an iPhone by USB, run `make device`, and choose *CarPlay Simulator* from the iPhone's menu in DeviceHub. Salem's own CarPlay screens need the CarPlay audio entitlement: simulator builds carry it, device builds will once Apple approves it (plan D11).

### Signing for a device

Simulator builds need no signing setup. For a device, create `Config/Local.xcconfig` (gitignored) with your team ID, and your own bundle ID unless you are the maintainer:

```
DEVELOPMENT_TEAM = ABCDE12345
PRODUCT_BUNDLE_IDENTIFIER = com.example.salem
```

Then, once:

1. Sign in to Xcode under *Settings > Accounts* with an Apple ID on that team. This is the only step that needs the Xcode GUI.
2. Connect the iPhone by USB, unlock it and tap *Trust This Computer*.
3. Turn on *Settings > Privacy & Security > Developer Mode* on the iPhone (it restarts), then confirm *Turn On* after unlocking.

`make device` builds, installs and launches the app on the first connected iPhone (`DEVICE=<UDID>` picks another; `xcrun devicectl list devices` lists them). The first run registers the device on the team and creates the development certificate and profile. After that the iPhone can also be reached over Wi-Fi.

### Editor setup (VS Code)

Install the recommended Swift extension. SourceKit-LSP understands `Packages/SalemKit` on its own; for the app target it needs xcode-build-server. Run `make lsp` once (it builds, then writes `Salem/buildServer.json`), then *Swift: Restart LSP Server*. The file must live in `Salem/`: at the repo root it would also claim the package's files, and `Package.swift` and the tests would show "No such module" errors. Completions for the app come from the last build, so build again after adding files or modules.

## Contributing

Agents and humans: read [AGENTS.md](AGENTS.md) first. It holds the conventions, commands and decision log.

## License

[MIT](LICENSE). Third-party licenses are listed in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
