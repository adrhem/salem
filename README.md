# Salem

A music player for iPhone, iPad and Mac, for people who keep their own music: a big, well-tagged library on a server at home, played as playlists that each behave their own way.

**Website, guide and FAQ:** [adrhem.github.io/salem](https://adrhem.github.io/salem/) ([en español](https://adrhem.github.io/salem/es/)).

<p align="center">
  <img src="docs/demo.gif" width="700" alt="Salem running on iPhone, iPad and Mac: the album library, Now Playing with cover art, a spectrum visualizer and synced lyrics, an artist's albums, and the Mac window with its sidebar, inspector and a Most Played track list.">
</p>

## Is it for you?

You have a NAS or a homelab with years of carefully tagged FLACs. You run rsgain. You have opinions about gapless playback. And you own an iPhone, an iPad *and* a Mac, you little capitalist pig. Salem is for you.

It plays the library you already curate on a server you control: any WebDAV or Subsonic server, Navidrome included. It doesn't organize files or edit tags; keep doing that where your music lives. No account, no analytics, no server of ours. Free and open source, today and always.

## Features

- **Your files as they are:** FLAC, ALAC, AAC, MP3, WAV and AIFF in the background, with the lock screen, Control Center and headphone controls. Sample-exact seeks and gapless albums (FLAC is stored remuxed into MP4, verified bit for bit; MP3 is gapless when its encoder wrote a LAME header).
- **ReplayGain** from your tags (e.g. rsgain): album gain in order, track gain shuffled, only ever lowering the volume.
- **Playlists with their own rules:** every folder (subfolders included), album and custom playlist has its own shuffle, repeat and what happens when you come back to it. Least Played First, and Most Played over 7 days, 30 days or all time.
- **A correct shuffle:** every cycle a fresh order that never starts with the track just played; each playlist's queue and position survive restarts. Up Next to reorder, remove or play next.
- **Library:** albums, artists, folders and playlists as lists or grids of covers; search as you type, ignoring case and accents. Smooth with 20,000 tracks.
- **Sync from your WebDAV or Subsonic server:** choose folders, keep them downloaded or play them on demand into a cache of the size you set. Files in two folders are stored once; Wi-Fi only if you want.
- **Now Playing:** format and quality, AirPlay, embedded lyrics (synced when they carry timestamps; a tap on a line jumps to it), an oscilloscope and a spectrum in sync with what you hear.
- **iPad and Mac:** a sidebar of shelves and playlists where there's room. On the Mac, a native app: the player in the toolbar, Now Playing in the inspector, tracks in tables, a mini player, and the output following each track's sample rate for a DAC.
- **Your devices in sync:** servers, playlists, rules and plays travel between your iPhone, iPad and Mac through iCloud, a folder on your WebDAV server, or a `.salem` file you export and import. Never the music; never a server of ours.
- **In English and Spanish.**
- **CarPlay:** the car's Now Playing with shuffle and repeat. Salem's own CarPlay screens are built and wait for Apple's entitlement.

## Install

- **iPhone, iPad and Mac:** [on the App Store](https://apps.apple.com/app/id6847888261). Salem needs iOS 27, or macOS 27 on a Mac with Apple silicon.
- **Mac alphas:** download `Salem.dmg` and `Salem.dmg.sha256` from [Releases](https://github.com/adrhem/salem/releases). Check the download in the folder that holds both: `shasum -a 256 -c Salem.dmg.sha256` prints `Salem.dmg: OK`. Then open the disk image and drag Salem onto Applications. It's signed with Developer ID and notarized by Apple, so it opens like any other app. It doesn't update itself: new alphas show up in Releases.
- **From source:** [Building](#building).

### Good to know

- **Opening a single file** (a double click in Finder, Open With, a tap in Files) just plays it, without adding it to your library.
- **Sharing a file to Salem** on iPhone or iPad (the share sheet, AirDrop) adds it to the library, in a folder named Received.
- **On This iPhone / On This Mac** is for copying music in by hand when there's no server; on the Mac, its card in Sources shows the folder in Finder.

See [docs/plan.md](docs/plan.md) for the plan and the reasoning behind each decision.

## Principles

- Native frameworks first: SwiftUI, AVFoundation, MediaPlayer, CarPlay.
- Few dependencies, all compatible with an MIT app on the App Store.
- No backend. Everything runs on the device.

## Requirements

- iOS 27 or later, or macOS 27 on Apple silicon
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
make run-mac   # build and open the Mac app
make run-mac ARGS="--profile beta"   # with a library and settings of its own, so your everyday one isn't touched
```

Each target's raw command is in the [Makefile](Makefile).

CI ([.github/workflows/ci.yml](.github/workflows/ci.yml)) runs `make check` on every pull request to `main`; pull requests merge only when it passes. A pushed `v*` tag also builds the Mac app's notarized `.dmg` ([.github/workflows/release.yml](.github/workflows/release.yml), [docs/app-store.md](docs/app-store.md)).

### Getting music in

From a server: set one up with [docs/servers.md](docs/servers.md), then add it in Sources and choose the folders to sync.

By hand: Salem also reads music from its Documents folder, which is shared with your Mac and the Files app:

- **Simulator:** `make run` once, then `make sim-music MUSIC="/path/to/Some Album"` copies that folder in. Run it again for more folders.
- **Mac:** *Sources › Show Salem's Folder in Finder*, then drag folders in.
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

Device and Mac builds carry iCloud (CloudKit) and push entitlements, to sync devices through iCloud. With your own bundle ID, turn on *iCloud* (with a container named `iCloud.<your bundle ID>`) and *Push Notifications* for its App ID under *Certificates, Identifiers & Profiles*; that needs a paid team, as a personal team can't use iCloud.

Then, once:

1. Sign in to Xcode under *Settings > Accounts* with an Apple ID on that team. This is the only step that needs the Xcode GUI.
2. Connect the iPhone by USB, unlock it and tap *Trust This Computer*.
3. Turn on *Settings > Privacy & Security > Developer Mode* on the iPhone (it restarts), then confirm *Turn On* after unlocking.

`make device` builds, installs and launches the app on the first connected iPhone or iPad (`DEVICE=<UDID>` picks another; `xcrun devicectl list devices` lists them). The first run registers the device on the team and creates the development certificate and profile. After that the device can also be reached over Wi-Fi. `make mac` signs the same way, with a profile it makes and registering the Mac on its first run.

### Editor setup

Any editor that speaks SourceKit-LSP works: Zed (its Swift extension), VS Code (the recommended Swift extension), Neovim and others. SourceKit-LSP understands `Packages/SalemKit` on its own; for the app target it needs xcode-build-server. Run `make lsp` once (it builds, then writes `Salem/buildServer.json`), then restart the language server (Zed: *editor: restart language server*; VS Code: *Swift: Restart LSP Server*). The file must live in `Salem/`: at the repo root it would also claim the package's files, and `Package.swift` and the tests would show "No such module" errors. Completions for the app come from the last build, so build again after adding files or modules. That build's platform wins: the Mac's own files (`Salem/macOS/`) resolve after `make mac`, iOS-only ones such as `CarPlay.swift` after `make build`.

### Adding a language

Salem speaks English and Spanish, the two languages its maintainer writes well; no others are planned, and a translation is welcome.

The text lives in two String Catalogs in `Salem/`: `Localizable.xcstrings` (every screen, CarPlay included) and `InfoPlist.xcstrings` (the local network prompt). English is the source; SalemKit has no text of its own (plan D28). A translation needs no Xcode:

1. `make strings-export LANG=fr` syncs the catalogs with the code and writes `build/strings/fr.xcloc`. Translate its `Localized Contents/fr.xliff` in any XLIFF editor, or upload it to Weblate or Crowdin. A count such as "%lld tracks" comes once per plural form the language has.
2. `make strings-import` reads every `.xcloc` in `build/strings` back into the catalogs (`XLIFF=<file>` for one elsewhere).
3. `make run ARGS="-AppleLanguages '(fr)'"` launches the simulator in that language: look for labels that no longer fit.
4. Commit both catalogs.

## Contributing

Salem's plan is complete, and its development goes on: bug fixes and better stability, efficiency and UX come first. A new feature has to meet a real need and fit the [principles](#principles), so open an issue to propose it before any code.

Agents and humans: read [AGENTS.md](AGENTS.md) first. It holds the conventions, commands and decision log.

## License

[MIT](LICENSE). Third-party licenses are listed in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

Salem stays under MIT because open work shouldn't come with strings attached — even as labs like Anthropic restrict public AI research while keeping their own uncapped.
