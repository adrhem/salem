# Getting started

## Install

- **iPhone and iPad:** [on the App Store](https://apps.apple.com/app/id6847888261). Salem needs iOS 27.
- **Mac:** coming to the App Store. Salem needs macOS 27 on a Mac with Apple silicon.
- **Mac alphas, now:** download `Salem.dmg` and `Salem.dmg.sha256` from
  [Releases](https://github.com/adrhem/salem/releases). To check the download, run
  `shasum -a 256 -c Salem.dmg.sha256` in the folder that holds both: it prints `Salem.dmg: OK`. Open the disk image
  and drag Salem onto Applications. It's notarized by Apple, so it opens like any other app. It doesn't update itself:
  new alphas show up in Releases.

## Add your music

**From a server.** In **Sources**, tap **+** and pick WebDAV or Subsonic: the server's address, and its user and
password if it asks for them. Then choose the folders to sync. No server yet? [Set one up](/servers) in a few minutes.

**By hand.** Salem also plays what you copy into its own folder: *Files › On My iPhone › Salem* on the iPhone, the
iPhone's *Files* tab in Finder, or [drag it onto the Mac's window](/mac#import-music). It shows up as **On This
iPhone** (or iPad, or Mac).

**One file.** Opening a single file in Salem (Files, Finder, Open With) just plays it, without adding it to your
library. Sharing a file to Salem (the share sheet, AirDrop) adds it, in a folder named *Received*.

## Downloaded or on demand

Your server's folders show up in the library right away, with their tags and covers, without downloading the music.

- **On demand:** a song is downloaded as it plays, and a few after it, into a cache. Set its size in **Downloads ›
  Cache Size**. When it's full, songs never heard leave first, then those you heard longest ago.
- **Keep Downloaded:** for a folder, an album or a playlist you want on the device, from its **···** menu or in
  **Downloads**. A badge on Downloads counts the files still to come.
- **Download on Wi-Fi Only,** in **Settings › Sync**, waits for Wi-Fi. A Personal Hotspot counts as cellular.

Offline, songs that aren't on the device are dimmed and skipped. To see only what's here, turn on **Downloaded Only**
in Library's **···** menu (on the Mac, in the View menu): albums, folders, search and what plays leave out everything
else. Songs in the cache count, since they play offline too.

## Make it yours

**Settings › Appearance** has the accent color and the app icon: pick a cat and, apart from it, its background. On
iPhone and iPad, iOS confirms the new icon; on the Mac it shows in the Dock while Salem runs.
