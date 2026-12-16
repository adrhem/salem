# Salem: plan and decisions

Why each decision was made, and the phases still to do. The short version of each decision is the Decision log in [AGENTS.md](../AGENTS.md); what was built lives in the code and in each phase's pull request.

**Status:** Phases 0–15 done; Salem's CarPlay screens wait for Apple's entitlement (D11). Next: 16 (release, waiting for the app icon).

Reference toolchain: Xcode 27.2, Swift 6.4, iOS 27.2.

## 1. Decisions

### D1. Minimum iOS 27
Current devices are the audience, and a fresh codebase shouldn't carry `#available` branches. Raising the minimum later is easy; lowering it means auditing every newer API in use.

### D2. AVQueuePlayer, with FLAC stored remuxed into MP4
- **Options weighed:** AVQueuePlayer (little code; the system handles interruptions, routes and AirPlay); SFBAudioEngine (gapless, but one product pulling ~19 packages, LGPL binaries and TagLib included, that can't be trimmed); our own AVAudioEngine player with libFLAC (exact, but a lot of delicate real-time code).
- **Spike (Phase 1, iPhone, iOS 27; code under the git tag `spike/d2-avqueueplayer`).** Native FLAC failed: seeks off by up to 21.7 s (11.3 s with a SEEKTABLE) while the player's clock reported the target, and a click and gap between tracks at every sample rate. The same frames remuxed into MP4 passed everything: sample-exact seeks under 0.1 s, no gap, 65 minutes locked in the background with no stall. A FLAC file has no index of its frames, so the demuxer estimates; MP4 carries a sample table with every frame's position and length.
- **Lossless by construction:** the frames are copied byte for byte; only the container changes. Every remux is verified by decoding it against `STREAMINFO`'s MD5 (or a decode of the original when that MD5 is empty or the sample width isn't 16 or 24 bits); a mismatch keeps the file out of the library. AVFoundation pads a native FLAC's last frame, so that comparison covers only the remux's samples.
- **Our own muxer:** `AVAssetWriter` can't pass FLAC through (−12735), and `AVAssetExportSession` declares the last, shorter frame at full size, which breaks gapless. ffmpeg is the reference in tests, never in the app.
- **Fallback:** SFBAudioEngine, if a later format or feature needs it.
- **`PlaybackEngine` protocol:** the engine holds only the current and next items and asks the controller for the next after each load and advance. The current track comes from `currentItem` (KVO), never from counting end notifications: the spike's count drifted. The queue lives in pure logic (D10).

### D3. Tags: AVFoundation for M4A, our own parser for FLAC
- The FLAC parser reads every Vorbis comment (ReplayGain, MusicBrainz IDs) and the PICTURE blocks, deterministically and tested with tiny fixtures. TagLib (C++, LGPL/MPL) is too much weight for one small format.
- The remux's `dfLa` box holds `STREAMINFO` only: Apple's decoder refuses one over 256 bytes (measured), which a cover or a real tag set exceeds. So tags live only in the database and covers in the artwork store; a rescan needs the original file.

### D4. GRDB
SwiftData has uneven performance on large data, a limited `#Predicate`, no full-text search and rough migrations. GRDB (SQLite, MIT) gives explicit SQL, FTS5, versioned migrations and observation. Tracks are per blob (D8), so a song in several folders shows once in albums and search.

### D5. One local SPM package
`Packages/SalemKit`, one target per concern: boundaries enforced by the compiler, and pure modules test with `swift test` on macOS in seconds. The player state is created and restored in the `AppDelegate`, not in a scene: iOS can launch the app with only the CarPlay scene.

### D6. XcodeGen
`project.yml` is the source of truth; `Salem.xcodeproj` is generated and gitignored (as Expo's prebuild does): CLI and editor work, no `project.pbxproj` conflicts. The Xcode GUI is needed once, to sign in under *Settings > Accounts*. The generated project would hold the app's `Package.resolved`, so dependencies are pinned with `exact:` in `Package.swift`.

### D7. WebDAV first: HTTPS, or HTTP to the local network only
- Downloads go on while the app is suspended only through a background `URLSession`, that is, HTTP(S). WebDAV needs nothing else and lists size, date and ETag. SMB (AMSMB2 is LGPL, SMBClient is young) and SFTP lose background downloads.
- A certificate iOS trusts needs a domain, while a server on an IP is one command (`rclone serve webdav`). So plain HTTP is allowed to a private, link-local or loopback IP, a `.local` name or a name without a dot (`NSAllowsLocalNetworking`), and an address typed without a scheme defaults to `http://` there. Anywhere else Salem refuses HTTP before sending anything: credentials never cross the internet in clear text.
- Credentials only when the server asks: adding a server lists it without them first, and a `401` brings up the user and password. A server open to its network (`rclone serve webdav` without `--user`) then has no user and nothing in the Keychain.
- An LGPL dependency, if one is ever approved, links dynamically, lists its license in `THIRD_PARTY_NOTICES.md` and in the app, and pins its exact version so anyone can relink it (not legal advice).

### D8. Sync: manifest diff, content-addressed storage
- A recursive listing `(path, size, date, ETag)` is diffed against the local manifest (`syncEntry`) by a pure planner. A download is verified (size, SHA-256, D2's remux) and stored as `blobs/<sha256>.<ext>`; the hash is always the server file's, so a FLAC stored as `.m4a` keeps its identity. One transaction per file, so an interrupted sync resumes.
- **Stored once:** byte-identical files are kept once even when selected folders overlap (different tags make different files). A blob's file goes when no path refers to it, after the commit; a sweep cleans up after a crash. A duplicate is still downloaded once before it's recognized: it saves disk, not bandwidth (a server-side hash would skip it).
- **A changed file keeps its history:** a path whose file changed (a retag) hands the old track's plays, its places in custom playlists and saved queues, and the playing queue's, to the new one, unless the old content is still at another path. Retagging is expected (the library is curated on the server), and starting its plays over emptied Most Played after an rsgain pass. Until the sweep, the old track is listed nowhere: a track counts in albums, artists and search only while a path points to it.
- **No deletes after a partial listing.** A selected folder that lists no audio while its files are stored counts as unlisted: a disk that didn't mount on the server looks like an emptied folder.
- Errors: 3 tries per file with backoff; an auth error stops and asks; with no network it waits for `NWPathMonitor`. Wi-Fi only by default. A paused server stays paused across launches.
- Music and Documents are excluded from iCloud backup. Files keep *complete until first user authentication*, so CarPlay and the locked screen can read them. Credentials in the Keychain.

### D9. `RemoteSource`, ready for more backends
Each backend is its own target that depends only on the `RemoteSource` contract in `SalemCore` (D18): it can't reach the database, builds without GRDB, and the planner, runner and UI don't know what's underneath. `SalemSync` depends on `SalemLibrary`, since the runner stores blobs. Capabilities (ranged reads, background downloads, OAuth) are added when the first backend needs them.

### D10. Playlists, rules and the queue engine
- A playlist has a source (a folder of one source, an album, a custom list, Most Played) and its own rules: shuffle, repeat (off, all, one), what coming back does (resume, or a new cycle) and, for folders, subfolders, on by default so an artist's folder plays every album. A file in two subfolders plays once.
- Each playlist keeps its own queue, `QueueState`: pure, with an injected random generator.
  - Shuffle on: Fisher–Yates with the current track first, so the music doesn't jump.
  - End of a cycle with shuffle and repeat all: a **new** order that never starts with the track just played (unavoidable with one track). Every cycle is a full permutation.
  - Repeat one: the same track at its end; a skip moves on. Repeat off: stops at the end, paused at the start of a new cycle.
  - Previous: in the first 3 seconds goes back, after them restarts the track, as Apple Music does. On a cycle's first track it restarts, except in order with repeat on, which loops to the last.
  - Tapping a track with shuffle on moves it right after the current one, so nothing unplayed is skipped.
  - Coming back follows the rule: resume keeps order and position; a new cycle reshuffles and never starts with that playlist's last track played.
  - Saved on every track change, and the second on pause, background and interruptions. A launch (CarPlay-only too) restores the last playlist paused at its second. After a sync, removed tracks leave and new ones join in order, or at random in the unplayed part when shuffled.
- Property tests run 1,000 cycles: each a full permutation whose first track isn't the previous cycle's last.

### D11. CarPlay before the entitlement is approved (amended in Phase 6)
- Signing a device build with an unapproved entitlement fails, so `com.apple.developer.carplay-audio` applies to simulator builds only (`[sdk=iphonesimulator*]` in `project.yml`); the condition goes once Apple approves it.
- Xcode 27's DeviceHub has no CarPlay window for a simulator, so Salem's own screens can't be seen until then. The system's Now Playing (transport, scrubbing, shuffle, repeat) is verified with CarPlay Simulator and an iPhone over USB.
- Tabs Playlists (the shelf, D20), Recent and Albums; no Folders tab, which would need navigation by levels (the shelf and Recent cover folders). Now Playing with shuffle, repeat and Up Next (D21).
- CarPlay's shuffle button steps off → items → collections; Salem shuffles tracks only, so collections turns it off.
- Over USB the route followed the file's sample rate; wireless CarPlay ran at 48 kHz whatever the file (the car resamples).

### D12. ReplayGain
- From tags computed upstream (rsgain), no ffmpeg. Album gain in order, track gain shuffled, each falling back to the other; switching applies from the next track.
- **Attenuation only:** each item's audio tap (D24) scales its samples by the gain; a positive gain plays at full volume. Raising needs a preamp or a limiter, and fidelity comes first. The mix goes on audio track 1 (`ponytail:` in `AVQueuePlayerEngine`).
- **The mix's volume doesn't survive an output change** (seen on the Mac): after the output device changes while a track plays (picked in Control Center, or a per-app audio router taking a relaunched Salem), the track plays at full volume for ~20 s before the gain comes back. The audio tap keeps running through it (the visualizer moves) and sees the samples before the mix's volume. So the gain lives in the tap: it scales each block in place, from the first sample, whatever the output does, and a change of the setting is heard at once. The mix's volume is only the fallback when Media Toolbox refuses a tap.
- Not over AirPlay: the receiver plays the file itself and skips the mix.
- One app-wide setting, not a per-playlist rule: rules are copied when a playlist is created (D15), so turning it off later would mean editing every album.
- Retagging changes a file's SHA-256: it's downloaded again (a whole library after a first rsgain pass), and keeps its plays and places (D8).

### D13. Tooling and tests
Swift Testing, one test target per module, XcodeBuildMCP for agents. What needs iOS (the audio session, CarPlay) is verified on the simulator or a device.

### D14. Album identity
Album artist (else artist) plus album title, trimmed and case-folded in Swift (`Track.albumKey`, indexed; SQLite's `lower()` folds only ASCII, so "Éxitos" and "éxitos" would split). Discs join one album. A MusicBrainz ID would split an album when only some tracks carry it. Two albums with the same artist and title merge; accepted.

### D15. Preferences in `UserDefaults`
The default rules for new playlists and view preferences are preferences, not library data. A new playlist copies the defaults; changing them later leaves existing playlists alone.

### D16. Covers
Only JPEG, PNG and HEIC in, with a pixel limit. Stored as two JPEGs, at most 1,500 px and a 600 px thumbnail (a grid cell is ~570 px at 3×), named by the embedded image's SHA-256 so an album converts once. Re-encoding drops EXIF (a location can hide there) and CMYK. The original stays in Documents or on the server. Cells decode their thumbnail off the main thread, only while on screen.

### D17. Play counts
One play per listen: at the track's end, or once half has played (so a seek past half counts). Repeat one counts each time around. Albums and folders sum their tracks'. A retagged file keeps its plays (D8).

### D19. Folders hidden from albums
Playlists kept as folders would make a one-track album of each song. Any folder can be hidden from albums by hand ("Hide From Albums"), with its subfolders: no folder name to learn. A track forms no album only when every copy of it is under a hidden folder. Hidden tracks still play in their folders and show in search.

### D20. The Playlists shelf shows what was added
Playing a folder or an album makes it a playlist (rules, queue) but doesn't put it on the shelf: an album describes itself, and a folder played once isn't a chosen playlist. The shelf holds custom playlists and folders added by hand ("Add to Playlists"), the latest played first. Removing one keeps its rules and queue. Stored as `playlist.listed`, outside the `Playlist` value, so a copy held while it plays can't write it back stale.

### D21. Up Next edits the playing cycle
- Up Next lists the rest of this cycle: tap to play, reorder, remove, Play Next. Edits stay in the playlist's own queue, keep every cycle a full permutation (a removed track counts as played) and last until the cycle ends.
- Not a second queue: tracks from outside the playlist would need state of their own across the engine, previous, play counts and restore.
- History, above the current track, lists what played this cycle; removed tracks show there first, so Play Next undoes a removal.
- A shuffled playlist's screen lists its tracks in the order they play when that's known (playing, or resuming its saved queue), the played ones dimmed.

### D22. Least Played First
- A per-playlist rule under Shuffle: each new order favors the tracks played least (Efraimidis–Spirakis, weight `1 / (1 + plays above the least played's)`). Every cycle is still a full permutation; only what comes first changes.
- App-wide counts (D17), not per playlist: playlists overlap (an artist's folder, its albums, a custom list) and would split the same listening thin.
- No "most played first": it feeds itself. Most Played (D23) covers favorites.

### D23. Most Played
- An automatic playlist, first on the shelf: the top 100 over the last 7 days, 30 days or all time (rolling windows, so a week never starts empty), ties to the latest played. The periods count the dated plays (`play`); all time counts `trackPlay`.
- One playlist per period, each with its own rules and queue. Its queue follows the ranking when it's played again, not on every play.

### D24. Visualizer
- A spectrum and an oscilloscope in place of the cover in Now Playing, as pages swiped sideways (not a bottom-bar button: that bar holds ways out). Not in CarPlay, whose templates take no custom views. Reduce Motion keeps the cover.
- Samples come from an `MTAudioProcessingTap` on each item's mix: it changes nothing but the ReplayGain it applies (D12), after its copy, so fidelity and gapless hold (checked) and the drawing shows the track's own level. Its real-time callback copies into a lock-free ring buffer (`Atomic`), with no allocation, and copies nothing while no visualizer or playing mark is shown.
- In sync on any output: each block is stamped with its time in the track, and each frame draws the samples at `currentTime()`, so output latency (Bluetooth) is the player's to handle. The tap runs 0.1–0.5 s ahead of what's heard, never behind.
- A `vDSP` FFT into log bands from 40 Hz to 16 kHz, tilted 4.5 dB an octave so the treble moves. Drawn by `TimelineView` + `Canvas` under our own Metal shader (glow, scanlines; needs the Metal Toolchain). Our own designs, never classic players' skins or presets.
- Not over AirPlay: the receiver plays the file, so there are no samples and the cover shows. Sending the audio from the iPhone instead (`allowsExternalPlayback = false`) broke up on a Mac receiver. No more effort on AirPlay.

### D25. Listen without downloading: an on-play cache
- Each selected folder is on demand unless kept downloaded ("Keep Downloaded", off for new folders). A track on demand is in the library from its tags and cover, read through HTTP ranges; playing it downloads it whole and remuxes it (D2), and the next two download ahead. Seeks stay exact and albums gapless.
- **No real streaming:** it would need a server that serves chunks, or a muxer writing fragmented MP4 as bytes arrive. Dropped.
- The cache size is the user's (1 to 50 GB, in Downloads), and it always leaves 2 GB free. Evicted per track: never-listened first (oldest download first), then the least recently listened; never the track playing or the next two, nor what's kept downloaded. Keep Downloaded: a folder of a server at any depth, an album or a custom playlist, a flag on its playlist (each device's own, D31); a sync downloads their tracks, and they leave the cache. Stopped, the files stay, as the cache's: nothing is deleted at once. A track new to a kept album downloads at the sync after the one that reads its tags (`ponytail:`).
- **Downloads** (a tab, beside Sources): the space taken (downloaded, in the cache, available) with Sync Now, Clear Cache, Remove All Downloads and the cache size; what's kept downloaded, with what's left of each; and every folder of every server, at any depth, by server with the folder it's in, each with its toggle, searchable. Sources only says where music comes from: its per-folder toggles kept only a server's top folders, so a folder of playlists couldn't keep some of them. They moved to the playlist flags at launch (`Source.keptFolders` is left empty, `ponytail:`).
- Download on Wi-Fi Only covers playing too. Offline or out of reach, tracks not cached are dimmed and skipped, and come back when they're in reach.
- **Identity:** D8 knows a file by its SHA-256, unknown until it's downloaded. A track not downloaded gets a provisional ID (`~<sourceID>/<path>`), renamed to its SHA-256 everywhere in one transaction at its first download (and in the playing queue through a pure rename). Plays move with the rest, as for a changed file (D8). Evicting deletes the file, never the row or its plays. A file renamed on the server in a folder on demand loses its plays (`ponytail:`). Rejected: a local track ID apart from the content (it splits D8's shared files) and an alias table (a join forever for a one-time event).

### D26. Audio formats: one type per format (Phase 11)

- Each format is one `AudioFileFormat` type in SalemLibrary: its extensions, how it's stored and how its tags are read through ranges (D25). Adding a format is one file, one line in the list, its fixtures (`make fixtures`) and its tests. The list of extensions is derived from it, in SalemLibrary: SalemCore can't see the formats, and SalemSync already depends on SalemLibrary.
- Past that type nothing sees the format: tags are named as Vorbis comments, so the track's columns, ReplayGain (D12), albums (D14) and lyrics (D27) don't depend on it.
- **Tag systems apart from file formats:** MP3, WAV and AIFF all carry ID3v2, so one ID3 reader of our own serves the three (v2.3 and v2.4, text encodings, `TXXX` for ReplayGain, `APIC` covers, `USLT` lyrics), mapped to Vorbis names as the iTunes atoms are. Our own for D3's reason: every frame, not what AVFoundation chooses to expose.
- **Native only, no ffmpeg:** AVFoundation plays and decodes; our parsers read the tags.

| Format | Stored as | Tags |
|---|---|---|
| FLAC | remuxed into MP4 (D2), as today | Vorbis comments, our parser (D3) |
| M4A (AAC, ALAC) | cloned, as today | iTunes atoms through AVFoundation |
| WAV, AIFF | as they are | the `id3 ` chunk, else WAV's RIFF `INFO` |
| MP3 | as it is, opened with precise timing (the spike below) | ID3v2 |

- **WAV and AIFF** are PCM: exact seeks and gapless natively. Read by ranges, their chunks are walked by their headers, as an M4A's boxes are; an `id3 ` chunk after the audio is a second range. They take about twice FLAC's space: encoding them losslessly to ALAC at sync is left for when space bites (a `ponytail:` where they're stored). A float WAV couldn't go to ALAC anyway.
- **MP3:** a VBR file may seek approximately, and gapless needs the encoder's delay and padding (the LAME header). Read by ranges: ID3v2 states its size in its header, and the first frame's Xing or VBRI header gives the length.
- **MP3 spike (Phase 11),** with D2's tools (seek tap, split tones): playing it as it is with precise timing (`AVURLAssetPreferPreciseDurationAndTimingKey`), with a remux into MP4 and an edit list from the LAME header as the fallback. On the Mac, whose Core Audio parses and decodes MP3 as the iPhone's does; LAME 3.99 (a store's album) and 4.0, V0 and 320, with and without the Xing/Info header. Played as it is, it passed, so there's no remux:
  - **Seeks:** with precise timing, every measurable one of 20 into a 47-minute file landed on its sample, VBR or CBR, header or not (the tap's audio cross-correlated with a sequential decode; three targets fell in silence). Without it, VBR landed up to 7 s off; CBR stayed exact. The first far seek builds the frame table: about 1 s at minute 33 of a 93 MB file on a Mac, then 40 ms.
  - **Gapless:** Core Audio reads the LAME header's delay and padding, decodes exactly the original's samples and starts on its first one. Through `AVQueuePlayer`, a transition between two tracks measured the same as between the same tracks as WAV. Without the header nothing says what to trim: up to 2,000 samples more, a gap at each transition, as in any player.
  - So every item opens with precise timing; for MP4 and WAV, whose tables are exact already, it costs nothing.
- Out of scope: Ogg Vorbis, which iOS doesn't play natively.

### D27. Lyrics: embedded only (Phase 11)

- From the file's own tags: FLAC's `LYRICS` (or `UNSYNCEDLYRICS`), M4A's `©lyr`, ID3's `USLT` (D26).
- Lines with LRC timestamps (`[01:23.45]`) show synced: the current line follows the track's time. Anything else shows as plain text.
- Opened from Now Playing's bottom bar (a way out, AGENTS.md): a sheet on the iPhone, a side panel where there's width (Phase 13).
- **No online lookup** (LRCLIB and the like): lyrics belong to their publishers whatever the service's license, so it's a gray area for the App Store; and the service would learn what's played.

### D28. Localization (Phase 11)

- String Catalogs in the app target: `Localizable.xcstrings`, and `InfoPlist.xcstrings` for the permission texts. English is the source, Spanish the first translation.
- SalemKit holds no UI text: it returns values (an enum for why a download is blocked, say) and the app words them, so there's one catalog. A failure saved in the database (why a file didn't import) is saved as a value too.
- Translators don't need Xcode: `make strings-export LANG=<code>` writes an XLIFF (`xcodebuild -exportLocalizations`) and `make strings-import` reads it back, which also suits Weblate or Crowdin later. The README explains adding a language.

### D29. Subsonic and OpenSubsonic as the second backend; no server of our own (Phase 12)

- Navidrome, Gonic and others already index a library and serve it; a server of our own would compete with them for years. Salem talks to them instead, as one more `RemoteSource` (D9, D18): `SalemSourceSubsonic`.
- `getIndexes` and `getMusicDirectory` browse the server's tree, which is what the server makes of it: Gonic and Airsonic list the real folders; Navidrome (0.65) lists artist › album from the tags, and its song `path` is made up (the real one only with the admin's `reportRealPath`, and absolute). Accepted: on Navidrome a folder playlist (D10) is an album. Whoever wants the real folders serves the same folder over WebDAV.
- A `RemotePath` is built from the folder names walked, never from the song's `path`. The backend maps paths to the server's IDs as it lists, and walks from the root for one it hasn't seen: no change to the contract or the schema.
- **Changes:** the API has no date per file (Navidrome's `created` is when it imported the file, Gonic's the first scan's mtime), and a retag that keeps the size (rsgain) changes neither `size` nor `created`. So `modified` is `created`, and the ETag is a hash of what the server says about the song (tags, ReplayGain, size), without each user's own data (plays, stars, rating), the server's IDs (a rebuilt index renumbers them) or `coverArt` (on Navidrome it can name the album's cover, so a new `cover.jpg` would download the album again): a retag is seen once the server rescans it, if the server shows the tag that changed (Gonic 0.23 sends no ReplayGain, so an rsgain pass goes unseen there). Rejected: a `HEAD` per file for its `Last-Modified`, one request per track per sync.
- `download` returns the original file, byte for byte (never `stream`, which may transcode), and answers ranged requests on Navidrome and Gonic. So D2, D8 and D25 hold as with WebDAV: tracks on demand read their tags and covers from the file through ranges, never from the API.
- **Tags from the file only** (D3). Navidrome and Gonic never write files: the API's tags are the file's, and where one is missing it carries filler (`[Unknown Artist]`, the file name as the title), which Salem already does its own way. What the API adds is a folder's loose cover image, which Salem doesn't read over WebDAV either (an idea for both).
- Auth: a token and salt (`md5(password + salt)`), or OpenSubsonic's API key where the server offers it (Navidrome does, Gonic doesn't); secrets in the Keychain; HTTPS, or plain HTTP to the local network only (D7), since they travel in the URL. Errors arrive as HTTP 200 with a code: 40, 41 and 44 mean wrong credentials.
- The background download session and the HTTP helpers aren't WebDAV's: they live in `SalemSourceHTTP`, which both backends depend on. The app keeps one session.
- Several clouds behind one source (Google Drive, Dropbox, OneDrive, a disk): rclone's `union` remote served as WebDAV, documented in `docs/servers.md`. Each user's own credentials stay on their own server, so Salem needs no OAuth app review and no Google security assessment.

### D30. iPad and Mac (Phases 13 and 14)

- **iPad:** the same app (`TARGETED_DEVICE_FAMILY` 1,2). Layouts follow size classes, not the device: a sidebar where there's width, tabs where there isn't, so a foldable iPhone and iPad windows need nothing more. The iPad takes every orientation and window size (iPadOS 26 deprecated `UIRequiresFullScreen`); the iPhone stays portrait.
- **The sidebar:** the shelves (Playlists, Artists, Albums, Folders), every playlist on the Playlists shelf (custom ones and the folders added to it), Downloads, Sources and Settings. An artist opens its albums, as a list or a grid. On the Mac the playlists reorder by dragging, an order kept on each device (D15); the rest, and the iPad's, by name. Where there's no width, the tabs and the iPhone's shelf picker stay as they are; search stays in the content, not a search tab, which would add a button to the iPhone's tab bar.
- **Now Playing** opens full screen on the iPad (a button in its corner makes it a sheet, remembered, for whoever wants it discreet), in two columns where there's width: the cover or visualizer beside the controls, and Up Next or the lyrics as a panel, picked with the same bottom-bar buttons that open them as sheets on the iPhone (D27). No volume slider, no tab of file details (the format badge has them). Now Playing docked as a side column while browsing waits until the two-column sheet has been used on an iPad: it would keep the visualizer drawing, and an iPad in portrait is still regular width.
- **Navigation per window:** iPadOS offers a new window (the scene manifest allows several, for CarPlay), so the tab and the screens open belong to each window, not to the app.
- **Mac:** a native SwiftUI app from the same target (XcodeGen's `supportedDestinations`), not Mac Catalyst, which reads as a large iPad: menus, keyboard shortcuts and windows as a Mac app has them. macOS 27, so Apple silicon only. SalemKit already builds and tests on macOS; iOS-only code (`AVAudioSession`, CarPlay, UIKit) stays behind `#if os(iOS)`. Music comes from Sources as on the iPhone (D8 unchanged), not from a local folder read in place: the library lives on the user's server.
- **Bit-perfect on the Mac:** iOS follows the file's sample rate (Phase 6's logs), but macOS keeps the output device's rate and resamples. So Salem sets the device's nominal rate (`kAudioDevicePropertyNominalSampleRate`) to each track's as it becomes the current one, when the device offers it; a change of rate between tracks costs a gap, accepted. It changes the device for every app, so it's a setting (Match Sample Rate, on), and it acts only as a track starts playing, never on launch. ReplayGain still scales the samples: bit-perfect needs it off.
- **The Mac's window** (Phase 14; from wireframes taken as suggestions):
  - The iPad's sidebar, in a `NavigationSplitView` of its own with one navigation stack per sidebar row: on the Mac, a sidebar `TabView`'s tabs share one stack, which keeps the path of the first tab shown. Back is the toolbar's first item, apart from the player (⌘[). A playlist's row marks what plays with the bars that follow the music; its context menu plays, shuffles, renames or deletes a custom playlist, or takes a folder off the shelf.
  - The album grid zooms (−/+, ⌘− and ⌘+).
  - The toolbar is the player, as Music's: shuffle, previous, play, next, repeat, the current track with its scrubber and format badge, AirPlay, search (⌘F). Always in sight, so the window has no bottom bar for what plays and no full-screen Now Playing.
  - Now Playing is the inspector: the cover or the visualizer (the iPhone's pages) over Up Next or the lyrics, shown and hidden with the system's inspector command. Drawing only while it's open keeps D30's worry about the visualizer away.
  - Track lists are a `Table`: columns that hide (ReplayGain hidden by default), double click plays, several rows selected for the context menu, Delete and dragging edit a custom playlist. **No sorting by column:** a playlist's order is its rule (D10, D21), and a sorted view would lie about what plays next. The album grid stays as on the iPad. A table can't sit in a list, so a folder with subfolders keeps the iPhone's list (`ponytail:`).
  - Settings in its own window (⌘,), a tab for each of the iPhone's screens (Playback, Sync, Visualizer, Appearance) with the same forms; About in the app menu; Sources stay in the sidebar.
  - **A mini player window**, in the spirit of the old desktop players that lived in a small window above everything: the cover or the visualizer, the track, the scrubber and the transport, with Float on Top. Our own design (D24), never a classic player's skin.
  - **No volume slider and no volume shortcuts:** the app's volume scales the samples, which breaks bit-perfect; the keyboard's volume keys and Control Center change the device's. No file details tab, as on the iPad.
  - The visualizer in a window of its own (full screen on a second display), opened with a double click on it or ⌘T; its controls show while the pointer moves and hide with it. Window › Salem (⌘0) brings a library window back, as Music's does; the mini player opens with ⇧⌘M (⌥⌘M is the system's Minimize All).
  - **One playback menu:** Play or Pause, Next and Previous, in that order, in the Dock icon's menu and on a right click on the menu bar icon (under the track, and only while something is loaded), and in the visualizer's and the mini player's context menus.
  - **A menu bar extra** with the mini player, on unless Show in Menu Bar is turned off in Settings › Appearance.
  - **The output device, picked in Salem:** a menu beside AirPlay lists System Default and each output device, remembered; AVFoundation routes the player to it (`audioOutputDeviceUniqueID`), and Match Sample Rate sets that device's rate, not the system output's. Music then goes to a DAC while the system's sounds stay on the speakers, with no per-app audio router in between (which also changes the output under Salem at every launch, see D12). A device that's unplugged falls back to the system output until it returns; mid-track, the track pauses at its second instead of being skipped (Core Audio fails both the playing and the queued item), as iOS pauses when headphones are unplugged, so music doesn't burst from the speakers.
- **No Apple Watch app, for now:** watchOS's own Now Playing already controls Salem with no code (play/pause, skip, volume). An app would add shuffle, repeat and choosing what plays, and needs a watch to test it on (Ideas).
- Minimum versions with D1: macOS 27.

### D31. Sync between devices: one package, three ways to carry it (Phase 15)

- **What travels:** what the user made, never the music (each device syncs that from its Sources, D8) nor what each device decides for its own disk and network.

| Data | Shared | Kept per device |
|---|---|---|
| Servers | kind, name, URL, user, selected folders | passwords (a device asks on its first `401`, D7), Keep Downloaded, paused |
| Playlists | custom playlists (name, tracks), every playlist's rules, the shelf (D20), Hide From Albums (D19) | — |
| Plays | every device's (D17) | — |
| Playback state | the playlist playing, its queue and second (D10) | every other playlist's queue |
| Settings | default rules, ReplayGain, the accent, the visualizer, Most Played's period | layouts, sort orders, Now Playing's presentation, the cache size, Wi-Fi only |

- **Each device picks what it syncs**, one switch per row of the table, in Settings › Sync; Playback State is off by default. A kind turned off is neither sent nor taken by that device, and what it already took stays. Turning it on again merges as usual, since stamps decide; and a part missing from a package deletes nothing, since deletions travel as tombstones. With Servers off a server's identity (kind, address, user) still travels, so a folder's rules and plays match the same server on both. Export and Import always carry everything: a file is a backup.
- **A server that arrives from another device is on demand** (D25): Keep Downloaded is each device's own, so a small iPhone never starts downloading a library the Mac keeps.
- **Playback state, to continue on another device:** each device sends what it has loaded, stamped when it last played; a device that isn't playing takes a newer one, paused at its second. One that plays never takes it, so the music is never cut; its next save is the newer one. The exception is a track just restored, in its first 20 seconds: a car plays it as it connects, before the sync is back. Sent at each track change and pause, besides launch and the foreground. Only what plays travels, not every playlist's queue: a package grows with one queue (a 20,000-track folder's is ~1.4 MB of JSON before the zip; `ponytail:`), not with every playlist played.

- **Identity:** tracks already match across devices, as a track is its file's SHA-256 (D8), and custom playlists list them by it. Sources and playlists get a UUID (their integer IDs are each database's own). Provisional IDs (D25) and folder playlists name a source by its local ID: they're translated to its UUID at the package's edge, not renamed in the database.
- **Merging:** a pure function, tested for being idempotent, commutative and associative. Sources, playlists, hidden folders and shared preferences: the latest change wins, per record, with deletions kept as tombstones; editing the same custom playlist on two devices before they sync keeps the latest as a whole: a track added on the other is lost (`ponytail:`; merge its tracks as additions and removals if it bites). Plays never conflict: each device counts its own, a total is the sum over devices, and another device's count only grows, so merging keeps the largest. Plays of a file a device hasn't got yet wait in a table of their own, without a foreign key to `blob`; Most Played and Least Played First read both.
  - **A change is stamped where it's written** (when, and on which device), not found by comparing with the last package: that comparison would take a track renamed from its provisional ID to its SHA-256 for an edit. A playlist only played isn't an edit, so it never overrides rules set on another device; what a library held before sync is stamped as the oldest change there can be, so any real edit wins over it. A stamp more than a day ahead of the clock is ignored. Preferences live in `UserDefaults`, which has no stamps: a value different from the last one synced is the change.
  - **A custom playlist's track travels by SHA-256 and by path:** a device that plays a server on demand knows its tracks only by path (D25). One not there yet waits under the provisional ID its path will get, which the scanner hands to the stored track however it arrives.
  - **A server removed on one device is removed on all**, with its music, as if removed by hand. The same server added on several devices before they first sync (same kind, address and user) becomes one, under the smallest of their IDs. Each device's Documents is the same source to the others (`documents`), so a folder's rules follow the same folder there.
  - **Plays travel as counts, and their dates for 30 days**, Most Played's longest period: a package doesn't grow with every play ever.
- **One format, a `.salem` package:** a zip of JSON parts, as Office's `.docx` is: a `manifest.json` (format version, device, date, the parts) and one part per kind of data. A package carries everything its device knows, other devices' plays included, so a backup and a sync are the same file, and merging one twice changes nothing. A reader refuses a newer major version and skips parts it doesn't know. Its type is declared as conforming to `public.zip-archive`.
  - **Zip of our own** (as D3's FLAC parser): writing and reading our own entries takes the central directory, CRC-32 and the Compression framework's raw deflate; no dependency. ZIPFoundation (MIT) if it outgrows that.
- **Three ways to carry it**, chosen in Settings › Sync (one at a time):
  - **A file:** Export and Import, through the system's file picker and share sheet (AirDrop, any cloud the Files app reaches). Importing merges, so restoring a backup on a new device is importing into an empty library. A package opened in Salem from elsewhere asks first: it may come from anyone, and it adds servers.
  - **A WebDAV folder** on one of the Sources (its credentials), `Salem` at its root by default. Each device writes only its own package (`devices/<device UUID>.salem`, uploaded beside it and moved into place, as a `MOVE` is atomic) and reads the others': nobody writes another's file, so there's no locking. It needs a server that lets that user write; the music folders can stay read-only. Subsonic offers no files of its own: a Subsonic-only user syncs through iCloud or a file.
  - **iCloud, through CloudKit:** the same per-device packages, one record per device in a zone of the user's private database, its package an asset. No schema beyond that record, no files in iCloud Drive (which some users turn off, and which syncs when it sees fit), the standard for most users, at no cost (the iCloud capability comes with the developer account; what it stores counts against the user's iCloud). Its schema is deployed to production in the CloudKit Console once, before the App Store.
    - **Read as the zone's changes from the start**, so no query index is set up by hand. Not `CKSyncEngine`: it syncs records one by one, with change tokens and state to keep, where devices read every package and write their own.
    - **A database subscription's silent push** makes the other devices sync within seconds. A sync that leaves this device's package as it was writes nothing (WebDAV too), so it never tells the others to sync for nothing; nor does the second of a queue playing, which moves at each save: its track changes and pauses send it, or two devices would push each other for as long as one plays.
    - **The Mac signs with a provisioning profile**, which iCloud needs; with it, the Mac keeps server passwords in the data protection keychain, Salem's own. The login keychain's internet passwords are shared with Finder and Safari, and macOS asks before Salem reads one another app (or another signature) saved. Not migrated: a server asks once on its first `401`.
- **What an import took** is shown after it, or "Nothing new": the merge returns a summary as values (D28), in a sheet (a window on the Mac). Last Sync opens the latest automatic sync that took something, not the latest one: syncing on every return to the foreground, that one is nearly always empty.
- **When:** at launch, coming to the foreground and leaving it, and when playback state changes (above), or at once with Sync Now; through iCloud, also when another device's change is pushed. A track change or a pause only sends this device's package, without reading the others'. CarPlay connecting syncs and disconnecting sends, since a launch from CarPlay alone never brings the app to the foreground. The Mac syncs on each return to Salem, as its scenes stay active while their windows show. A package from a newer Salem stops the sync rather than lose what it shares. `ponytail:` not a few seconds after each library change; debounce them if two devices open at once show stale.
- Rejected: iCloud Drive as a fourth way (CloudKit covers it, sooner); syncing over the local network between the two apps (Bonjour), which needs both open at once on the same network, while iOS suspends Salem when it isn't playing.

### D32. Distribution: Mac alphas on GitHub, then the App Store
- Until the App Store approves the app (and Apple the CarPlay entitlement), every release is a GitHub pre-release with the Mac app only: a `.dmg` signed with Developer ID and notarized, so Gatekeeper opens it, and its SHA-256 beside it. Unsigned would need *Open Anyway* in System Settings on each install.
- Built by CI when a `v*` tag is pushed (`gh release create` pushes one), after `make check`, and uploaded to the tag's release, created as a pre-release if it's missing: the version comes from the tag (`v0.2.0-alpha.1` is 0.2.0), the build number from the run. `make dmg` does the same locally. The certificate and the notary's API key are repository secrets.
- No `.ipa`: outside the App Store it installs only on registered devices; iOS alphas go through TestFlight.
- No update check in the app and no Homebrew cask: the Mac App Store updates the Mac app, and alphas are few. Both are worth it if many people use the alphas (a cask in a tap of our own; homebrew/cask takes only notable projects, and no pre-releases).

### D33. A file opened in Salem plays without joining the library
- Salem is for a library curated on a server the user controls (D7, D29), not a folder of stray files. A file opened in place (a double click in Finder, Open With, the Dock, a tap in Files) only plays: copied into the library, a Mac would hold a second copy of a library it already syncs, in a folder that's awkward to tidy.
- A copy iOS hands over (the share sheet, AirDrop) is a deliberate "give this to Salem", and joins the library in `Received`, a folder of Documents like any other. One of the same name already there is kept when it's the same file, numbered when not. One at a time on iOS: its share sheet hands over one, and a Share Extension (a target of its own) is left out (`ponytail:`).
- Music files are declared as types Salem opens as an alternate, so Music stays the default player.
- Played through the library's own machinery, so gapless, ReplayGain, Now Playing, the lock screen and CarPlay all work: the files are imported into a hidden `opened` source and played as its folder. That source is left out of every list (Sources, Albums, Search, folders, Recent, the shelf), of plays, of the cache and of sync between devices; a track also in the library keeps its place there. Only what was opened last is kept: opening others replaces it, and the next sweep deletes what nothing else uses.
- Rejected: a player beside the library's for stray files (a second Now Playing, lock screen and queue to keep in step); leaving it to Quick Look (the Mac would never open music in Salem).

### D34. Importing music on the Mac
- A Mac user whose music sits in a folder, not on a server, needs a way in that isn't finding Documents in Finder (D30 keeps the Mac on Sources, and Documents is one). Dropping files or folders anywhere on the window, or File › Import Music… (⌘O), puts them in Documents with their folders, which become folder playlists, and scans it.
- Copy or move is asked each time. Copying keeps the originals, so the music may take twice the space (on the same APFS volume a copy is a clone and takes none until edited); moving leaves it only in Salem's container.
- An `.m3u`/`.m3u8` becomes a custom playlist: its entries, absolute or relative to where it was made (Music's exports, Windows paths), name what was imported with it, where it went; else a song in Documents by the end of its path (its folder and name, case and Unicode form aside; a tie is no match). A song it lists that isn't there is copied in from where the playlist points, into a folder named after it: the sandbox lets Salem read Music and Downloads (read-only entitlements, in the privacy policy), where Music's exports and loose downloads are; never moved, as it may be Music's library. Elsewhere, the one song in Documents by that name, if there's one; songs still not found are counted, not guessed.
- A folder imported where one by that name is takes in what's new, so importing an artist again after a new album doesn't copy the rest twice; a file by the same name but different is numbered. Music's library XML is left out.
- Rejected: reading a folder in place (D30), and copying files opened in place (D33).

### D35. Downloaded Only
- With listen without downloading (D25), most of a server's library may not be on the device; offline (a car without signal, a flight) the dimmed rows are clutter. One app-wide switch, as Apple Music's: in Library's ··· menu on the iPhone and iPad, in View on the Mac; CarPlay follows it. Saved per device (D15), not synced (D31).
- On, albums, artists, folders and sources with nothing on the device are hidden, and the songs not on it everywhere, search included; an album counts only what's here. What's on the device is any stored file, the cache's included: it plays offline as well.
- Custom playlists stay listed even with nothing here, so they can still be edited; their songs are filtered like the rest. Most Played keeps its ranks.
- What plays is filtered too: the playing queue is reconciled as after a sync, so an edited cycle (D21) keeps its order and only loses or regains songs. Adding an album or folder to a playlist still adds all of it.
- Rejected: a Downloaded tab or shelf of its own (a second copy of every view), and a filter per view (one more control on every screen for the same need).

### D36. App icon
- Several drawings of the icon's cat (and its record), each on a background picked apart from the accent color: Settings › Appearance, a screen of its own now, with the accent color. Each device's own (D15), not synced (D31): the iPhone confirms every change in an alert.
- The iPhone and iPad switch between alternate icons that ship in the app, one for every drawing and background. As `.icon` files each weighed ~7 MB (the system's renditions for every appearance), ~400 MB for all of them; as flat 1,024 px PNGs ~330 KB, ~20 MB in all, less once the App Store thins the app for a device. So the app's own icon stays an `.icon`, with Liquid Glass, and the others are PNGs: the system tints them for dark and tinted Home Screens, without the glass.
- `make icons` draws them from the SVGs in `Art/Icons` into an asset catalog under build/, with AppKit, so neither the repo nor CI holds the PNGs or a converter; the colors live in one Swift file that the app and the drawing code share. Every build makes them first, again only when a drawing or a color changed.
- The Mac has no alternate icons (changing the bundle's would break its signature): the Dock shows the one picked while Salem runs, drawn there with the profile's tag.

### D37. Website
- People who aren't developers need a place to learn what Salem is, install it and set up a server, in their language, without reading the repo. A website on GitHub Pages: no host of our own, free for a public repo.
- VitePress builds it from the Markdown in `docs/`, so the guides stay plain files the repo reads too: its default theme in the icon's teal, English at the root and Spanish under `/es/`, and its local search (an index built with the site, no outside service). The privacy policy keeps its URL: the app links to it. The plan and the App Store notes stay in the repo only.
- Published by the release workflow, after the Mac's `.dmg`, so the site describes the version out; or by hand from the Actions tab. The Pages environment takes `main` and `v*` tags only.
- VitePress is a Node dependency of the site, pinned exactly in `docs/package.json`; it isn't in the app, so not in `THIRD_PARTY_NOTICES.md`.
- Rejected: a static site generator that needs its own language toolchain (Hugo, Jekyll), and an outside search service (Algolia).

## 2. Phases

Ordered by dependency. Every step leaves something verifiable and a proposed commit message.

### Done

| Phase | What | Decisions |
|---|---|---|
| 0 | Scaffolding: XcodeGen, SalemKit, the Makefile | D5, D6, D13 |
| 1 | Engine spike, pure queue logic | D2, D10 |
| 2 | Local playback: FLAC parser and muxer, the Documents scanner, the playback controller | D2, D3 |
| 3 | Library: albums, search, covers, rules, a 20,000-track synthetic library | D4, D14–D17 |
| 4 | WebDAV sync: the MVP is complete | D7, D8, D9, D18, D19 |
| 5 | Custom playlists, Up Next, the Now Playing layout | D20, D21 |
| 6 | CarPlay | D11 |
| 7 | ReplayGain | D12 |
| 8 | Shuffle by plays, Most Played | D22, D23 |
| 9 | Visualizer | D24 |
| 10 | Listen without downloading; Settings as rows; the privacy policy | D25 |
| 11 | WAV, AIFF and MP3; embedded lyrics; Spanish; credentials only when the server asks | D7, D26–D28 |
| 12 | Subsonic servers (Navidrome, Gonic) as a second backend; the shared HTTP module; several clouds through rclone's `union` | D29 |
| 13 | iPad: a sidebar of shelves and playlists where there's width, navigation per window, Now Playing full screen in two columns, a Controls menu with keyboard shortcuts | D30 |
| 14 | Mac: a native app from the same target; the toolbar as the player, Now Playing in the inspector, tables, Settings and About, the mini player and visualizer windows, the output following each track's sample rate; then ReplayGain in the audio tap and the output device picked in Salem | D12, D30 |
| 15 | Sync between devices: the `.salem` package, by file, a WebDAV folder or iCloud; what an import took, Sync Now, what syncs, continuing on another device; files opened in Salem; Keep Downloaded from the library | D25, D31, D33 |

### Waiting for Apple: CarPlay (D11)
Once the entitlement is approved: see Salem's screens (tabs, covers, playing marks, Up Next; one tap on shuffle or repeat changes it once), launch the app only from CarPlay and check the queue and position, then drop the `[sdk=iphonesimulator*]` condition. In a car, check that previous on the steering wheel goes back a track (the log shows which command arrives).

### Phase 16: Release (D32; last, waiting for the app icon)
- **Mac pre-releases first:** the hardened runtime; `make dmg` (archive, Developer ID export, `hdiutil`, `notarytool`, staple, `.sha256`); a CI job on a pushed `v*` tag that needs `check` and uploads both with `gh release upload` (the only job with `contents: write`); the README says how to install an alpha and check its SHA-256. Needs a Developer ID Application certificate (only the account holder creates one) and an App Store Connect API key as secrets; with iCloud (Phase 15), a Developer ID provisioning profile too.
- The app icon, from an artist: an Icon Composer `.icon` file, built from separate layers (a background and one to three foreground layers, SVG or 1024 px PNG) so the Liquid Glass, dark, clear and tinted variants work.
- One App Store record for iPhone, iPad and Mac: the same bundle ID on every platform (universal purchase).
- CloudKit's schema deployed to production in the CloudKit Console (Phase 15 made it in development, where it's created on first use), and `aps-environment` production, which the export sets.
- Privacy manifest (`PrivacyInfo.xcprivacy`) listing the required-reason APIs in use when the phase starts (so far: `UserDefaults`, file dates in the scanner and the downloads, free disk space before a sync; GRDB ships its own), `THIRD_PARTY_NOTICES.md` checked against the dependencies.
- `make archive` and `make upload`, with `Config/ExportOptions.plist` (`app-store-connect`, automatic signing, build number managed by App Store Connect). The export runs with a system-only `PATH`: Homebrew's rsync breaks it with "Copy failed".
- `MARKETING_VERSION` 1.0.0, the same string as the App Store Connect version (a new record starts at "1.0").
- `docs/app-store.md` with the listing and the App Review notes; `docs/privacy.md` (Phase 10) checked again against the code, and its URL given to App Store Connect.
- App Review needs music to test with: Navidrome's public demo server through Add Server › Subsonic, and copying files in through Finder without a network. No server of our own to keep up; Salem ships no music, so Content Rights is "no third-party content" (guideline 5.2.3: it downloads only from servers the user adds).
- Screenshots from a Release build, with public-domain recordings and generated covers, the status bar at 9:41, one set per language: the `iPhone 18 Pro` simulator (1206 × 2622, the size App Store Connect asks for), a 13-inch iPad and the Mac.
- TestFlight, then submission.

### Ideas (unscheduled)
Not commitments: each starts with a proposal before any code. Salem must stay light enough for the smallest iOS 27 iPhones (iPhone 11, iPhone SE 2nd gen, 64 GB).

- **Inbox mode:** files copied into Documents are imported, verified and deleted, so a local FLAC isn't stored twice. Needs deleting tracks in the app and a setting (mirror or inbox).
- **Rules at a glance:** a playlist's rules visible where it is, without opening Rules.
- **Search: Show All** per section (search lists at most 10 of each kind).
- **Duplicate as Playlist:** copy a folder's tracks, in order, into an editable custom playlist.
- **Clear listening history** (last hour, today, all time), for privacy: a play takes ~170 bytes.
- **The sync's progress in the Mac's menu bar extra.**
- **Apple Watch:** a remote for the iPhone through WatchConnectivity (Now Playing with shuffle and repeat, the Playlists shelf to start one), no music on the watch. Needs a watch to test it on.
- **Apple TV:** tvOS gives apps no persistent local storage, only caches the system may purge, so the library and its music (D8) would be a cache rebuilt from the server; the remote's focus needs screens of its own. Needs a device to test. Today Salem plays to an Apple TV through AirPlay.
- **Sort names:** sort and index by `ALBUMARTISTSORT`, `ARTISTSORT`, `ALBUMSORT` (M4A `soaa`, `soar`, `soal`) so "The Beatles" goes under B.
- **More sync sources,** after the release. All MIT-compatible: no SDKs, `URLSession` and system frameworks.
  - **A Files folder first:** a folder picked in the system picker, kept as a security-scoped bookmark, reaches whatever Files reaches: iCloud Drive, the Dropbox, Google Drive and OneDrive providers, USB drives, and SMB through Files › Connect to Server. No dependency, no OAuth. Limits: copies only while Salem runs, and each provider's quality varies.
  - S3-compatible (SigV4 with CryptoKit, presigned URLs download in the background), Dropbox (OAuth PKCE, a free production review), OneDrive (free app registration). Google Drive directly has a **recurring cost**: reading the whole Drive is a restricted scope with a yearly paid security assessment; through Files it's free.
  - **Money, to decide:** MIT allows selling the app, and the name is protected as a trademark. Option: a one-time "Salem Pro" purchase for cloud backends of our own; WebDAV, Subsonic and Files stay free.
