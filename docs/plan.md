# Salem: plan and decisions

Status: **Phases 0 (scaffolding), 1 (engine spike + queue logic), 2 (local playback), 3 (library and playlists) and 4 (WebDAV sync) done: the MVP is complete. Phase 5 (custom playlists) done. Phase 6 (CarPlay) built: the system's Now Playing is verified, and Salem's CarPlay screens wait for Apple's entitlement (D11). Phase 7 (ReplayGain) done. Phase 8 (shuffle by plays) done. Phase 9 (visualizer) done. Phase 10 (listen without downloading) done. Next, simplest first: Phase 11 (more formats, embedded lyrics, Spanish), Phase 12 (Subsonic), Phase 13 (iPad), Phase 14 (Mac), Phase 15 (Apple Watch), then Phase 16 (release, waiting for the app icon).** The short version of each decision lives in the Decision log in [AGENTS.md](../AGENTS.md); this file keeps the reasoning.

Reference toolchain: Xcode 27.2, Swift 6.4, iOS 27.2.

---

## 1. Summary

- **Goal:** a native, simple and stable player for libraries of thousands of FLAC/M4A tracks with good tags and embedded covers, organized around playlists.
- **MVP** (Phases 0–4): background playback with system controls, playlists (folder-based) with per-playlist rules, a persistent queue with a correct shuffle, a library browser with search, and incremental sync from a WebDAV server.
- **After the MVP:** custom playlists, CarPlay, ReplayGain, shuffle by plays, a GPU visualizer, listening without downloading (an on-play cache), WAV, AIFF and MP3, embedded lyrics, Spanish, Subsonic, iPad, Mac and Apple Watch, App Store release. Optional and unscheduled: more sync sources, inbox mode.

---

## 2. Decisions

### D1. Minimum iOS version: iOS 27 ✅

The primary audience is current devices, and a fresh codebase should not carry `#available` branches for older systems. Raising the minimum later is easy; lowering it means auditing every newer API in use.

### D2. Playback engine: AVQueuePlayer, with FLAC remuxed into MP4 ✅

| Option | Gapless | ReplayGain | Background stability | Cost |
|---|---|---|---|---|
| **AVQueuePlayer** | Good for ALAC/AAC; not guaranteed for FLAC (verify) | Attenuation only via `AVAudioMix` (volume 0…1); boosting needs an `MTAudioProcessingTap` | Best: the system handles interruptions, route changes and AirPlay | Little code, no dependencies |
| SFBAudioEngine (MIT, built on AVAudioEngine, decodes FLAC with libFLAC) | Yes, it's the main feature | Through the AVAudioEngine graph, including positive gain | Mature | One product that pulls in ~19 packages, including LGPL binary frameworks (mpg123, LAME, libsndfile, Musepack) and TagLib. It can't be trimmed, so we would have to comply with the LGPL |
| Own AVAudioEngine player + libFLAC (BSD) | Sample-exact if the next file is scheduled ahead | Easy, including positive gain | Good, but we own interruptions, engine reconfiguration, seeking and time reporting | A small BSD dependency, but a lot of delicate real-time code. `AVAudioFile` alone has reports of slow FLAC seeks, so we'd need libFLAC |

Field reports on AVFoundation + FLAC are mixed: local FLAC playback has worked since iOS 11; there are isolated stall reports on iOS 17; seek issues reported so far involve streaming or `AVAudioFile`, not local files with `AVPlayer`. No report covers gapless FLAC with `AVQueuePlayer` directly. So we measure it.

**Spike (Phase 1). AVQueuePlayer passes if, on iOS 27 and on a real device:**
1. It plays 16-bit/44.1 kHz, 24/96 and 24/192 FLAC from local files.
2. Seeking in a long (60+ min) FLAC without a SEEKTABLE is fast and accurate to within 0.1 s.
3. There is no audible gap between consecutive tracks of a continuous recording. Test with a continuous tone split into two FLAC files with `afconvert`, plus a real live album.
4. It doesn't stall during a long background session with the screen locked.

**If it fails:** SFBAudioEngine is the recommended fallback (proven gapless, little code), at the cost of its dependency tree and LGPL compliance, the same playbook as D7's SMB section. We decide that only if the spike fails.

**Spike results (Phase 1, iPhone 16 Pro Max, iOS 27).** Native FLAC failed criteria 2 and 3. The same FLAC frames remuxed into an MP4 container (FLAC-in-MP4, `.m4a`, no re-encoding) passed all four.

| Criterion | Native FLAC | FLAC-in-MP4 |
|---|---|---|
| 1. 16/44.1, 24/96, 24/192 play | ✅ | ✅ |
| 2. Seek in a 61 min file, 20 random seeks | ❌ off by up to 21.7 s without a SEEKTABLE and up to 11.3 s with one (a point every 10 s), early or late, while the player's clock reports the target | ✅ sample-exact (0.0 ms) every time; each seek under 0.1 s |
| 3. Gapless (a tone split into two files, a live album) | ❌ audible click and gap at the split, at every sample rate | ✅ no click on the tones; no gap between two continuous tracks of a studio album |
| 4. Background session, screen locked | not run (fails 2 and 3) | ✅ 65 min, 22 track changes, a heartbeat every minute, no stall, error or interruption |

- **How it was measured.** Seek: a 61 min file whose samples encode their own position, read back with an `MTAudioProcessingTap` right after each seek and compared with the time the player reports. The simulator gave the same picture (native FLAC off by whole FLAC frames, up to ~20 s; ALAC and FLAC-in-MP4 exact). Gapless: by ear, with a 440 Hz tone split mid-cycle at 44.1, 96 and 192 kHz. Stability: a log with a heartbeat every minute and every stall, error, interruption and route-change notification.
- **Why (our reading).** A native FLAC file has no index of its frames, so AVFoundation's demuxer has to estimate where to land. MP4 carries a sample table (`stts`, `stsz`, `stco`) with the duration and position of every frame, so seeking and the end of the track are exact.
- **Decision: keep AVQueuePlayer and store FLAC as FLAC-in-MP4.** FLAC files are remuxed into MP4 when they enter the library. This keeps what made AVQueuePlayer the choice (system-handled interruptions, route changes and AirPlay, no dependencies). SFBAudioEngine stays the fallback if a later format or feature needs it.
- **The remux is lossless by construction.** The compressed FLAC frames are copied byte for byte; only the container changes. Decoded audio is bit-identical (checked with MD5 of the decoded samples), and the size stays about the same. Every remuxed file is verified by decoding it and comparing with the MD5 of the audio that FLAC stores in `STREAMINFO` (or with a decode of the original when the encoder left that MD5 empty, or for sample widths other than 16 and 24 bits); a mismatch keeps the file out of the library. AVFoundation decodes a native FLAC file with its last frame padded to full size, the same flaw behind the gapless failure, so that comparison only covers as many samples as the remuxed file has.
- **Our own muxer, in Swift.** `AVAssetWriter` can't write FLAC in passthrough (error −12735). `AVAssetExportSession` with the passthrough preset writes the file but declares the last, shorter frame at full size (4,608 samples), which breaks the exact length and with it gapless. ffmpeg gets it right and is the reference while testing (dev only, never in the app). The muxer walks the FLAC frames, so the FLAC parser (D3) reads frame headers too, not only metadata. Output follows the FLAC-in-ISO-BMFF spec: `fLaC` sample entry with a `dfLa` box, plus a sample table whose last entry has the real length.
- **Lesson for `PlaybackEngine`:** take the current track from `AVQueuePlayer.currentItem` (KVO), never by counting end-of-item notifications. The spike counted them and sometimes advanced twice for one track change, so its label drifted while the audio was correct.
- The spike code is kept under the git tag `spike/d2-avqueueplayer`.

Either way, the engine sits behind a small `PlaybackEngine` protocol (load current + next, play, pause, seek, events). The engine asks the controller for the next track instead of being told it, after a load and after every advance, so it never queues a track computed before an advance it hadn't reported yet. We need that protocol anyway to test the playback controller with a fake. `AVQueuePlayer` only ever holds two items, the current and the next one. The real queue lives in our pure logic (D10), not in the player.

### D3. Tags and artwork: AVFoundation for M4A, our own parser for FLAC ✅

- **M4A:** `AVURLAsset.load(.metadata)` reads iTunes atoms, including freeform `----:com.apple.iTunes:*` atoms (ReplayGain).
- **FLAC:** a pure-Swift metadata reader of about 150 lines. The format is simple and well documented: the `fLaC` marker, then metadata blocks. `STREAMINFO` (type 0) holds the duration and sample rate, `VORBIS_COMMENT` (type 4) holds UTF-8 `KEY=value` pairs, and `PICTURE` (type 6) holds the cover. It reads every key (ReplayGain, MusicBrainz IDs) deterministically, and it's tested with tiny fixtures.
- FLAC files are stored remuxed into MP4 (D2), so the parser reads the FLAC before the remux. The MP4's `dfLa` box holds `STREAMINFO` only, as ffmpeg writes it. The spec asks to keep all the native metadata, but Apple's FLAC decoder refuses a `dfLa` box over 256 bytes (measured in Phase 2: 256 decodes, 257 fails), which any picture and most real tag sets exceed. So tags live only in the database and covers only in the artwork cache; a rescan needs the original file.
- Rejected: TagLib (C++, LGPL/MPL), which is too much weight and license overhead for one small file.
- Artwork is extracted once at scan time, deduplicated by hash, and stored as files rather than database blobs. Thumbnails come from ImageIO (`CGImageSourceCreateThumbnailAtIndex`), which lists with thousands of rows need.

### D4. Library persistence: GRDB ✅

| Option | Pros | Cons |
|---|---|---|
| SwiftData | Native, no dependencies | Uneven performance on large datasets, limited `#Predicate`, no full-text search, rough migrations |
| **GRDB** (SQLite, MIT) | Explicit SQL, FTS5, versioned migrations, `ValueObservation` for reactive UI, in-memory databases for tests | One mature dependency |

Draft schema:
- `source`: where files come from: Documents or a server, with its address, user (the password is in the Keychain) and the folders chosen on it, as JSON.
- `blob`: one row per unique file content: SHA-256, size, local file name. This is the track identity (D8 dedup).
- `track`: tags read from a blob: title, artist, album artist, album, the album key (D14), disc, track number, year, duration, every tag as JSON (ReplayGain, MusicBrainz IDs), and the cover's file name in the artwork store (covers are files named by their SHA-256, shared by an album's tracks). One per blob.
- `sync_entry`: one row per remote path `(source, relative path)` with its remote size, mtime, ETag and the blob it points to. Many paths can point to one blob.
- `playlist`: one per source (folder or album), created the first time it's played or its rules are edited, with its rules as JSON (D10).
- `playlist_state`: one per playlist, its queue as JSON (order, position, second) and when it was last played; the latest is what launch restores.
- `track_play`: plays per track (a blob): a count and when it was last played (D17).
- `play`: each play with its date (migration v6), to count plays over a period; plays from before it are known only by each track's last one.
- `track_fts` (FTS5).

Albums are derived with `GROUP BY` or a view. Because tracks are per blob, a song present in several synced folders shows up once in albums and search.

### D5. Modules: one local SPM package ✅

`Packages/SalemKit` holds one target per concern (see the layout in AGENTS.md). Each module's API is explicit, because Swift's default access level is `internal` (module-private) and anything another module uses must be `public`. Pure modules build for macOS too, so `swift test` runs them in seconds with no simulator.

**Process-level composition root:** the player state (playlists, queue, position) is created and restored in the `AppDelegate`, not in a scene. iOS can launch the app with only the CarPlay scene and never create the phone UI scene. Both scenes read the same, already-restored object.

### D6. Project generation: XcodeGen ✅

- `project.yml` describes the app target: sources, Info.plist keys, entitlements, the background audio capability and the dependency on `SalemKit`. `xcodegen` generates `Salem.xcodeproj`, which is gitignored. Analogy: Expo's prebuild (Continuous Native Generation), where `app.json` is the source of truth and the native `ios/` folder is generated and disposable.
- Day-to-day work happens in VS Code + CLI: `xcodegen`, `xcodebuild`, `swift test`, XcodeBuildMCP. DeviceHub (the Simulator app before Xcode 27, separate from the Xcode GUI) runs the app. It has no CarPlay window for a simulator (D11).
- The Xcode GUI is still needed once: sign in with an Apple ID under *Settings > Accounts* so `xcodebuild -allowProvisioningUpdates` can manage device signing. Optionally later, Instruments for profiling.
- Signing: `Config/Shared.xcconfig` (committed) defines `PRODUCT_BUNDLE_IDENTIFIER = me.bincat.salem`. `Config/Local.xcconfig` (gitignored, optional include) sets `DEVELOPMENT_TEAM`. Contributors put their own team and bundle ID there.
- Dependency pinning: the generated project would hold the app's `Package.resolved`, but it's not committed. So dependencies are pinned with `exact:` versions in `Packages/SalemKit/Package.swift`, and that package's own `Package.resolved` is committed.

### D7. First sync backend: WebDAV over HTTPS ✅

iOS only lets downloads continue while the app is suspended or terminated when they go through a background `URLSession`, that is, HTTP(S). Any other protocol stops shortly after the app leaves the foreground, except for an occasional `BGProcessingTask` that the system schedules when it decides to.

| Option | Pros | Cons |
|---|---|---|
| **WebDAV over HTTPS** | `URLSession` only, so no dependencies. System-managed background downloads that resume with HTTP Range. `PROPFIND` gives size, modification date and ETag | Requires a WebDAV server with TLS, e.g. [hacdias/webdav](webdav-server.md) (tested), `rclone serve webdav --read-only` or Apache `mod_dav`, often in Docker |
| SMB via AMSMB2 (wraps libsmb2) | Works with existing Samba shares; SMB2/3; mature | LGPL-2.1; no system background downloads; a C dependency |
| SMB via SMBClient (pure Swift) | No C code | Documents SMB2 only; young project (0.3.x) |
| SFTP (SwiftNIO SSH based) | Reuses SSH | Heavy dependency; same background limits as SMB |

- **HTTPS, or plain HTTP on the local network only.** A certificate trusted by iOS needs a domain, which many home setups don't have, while a server on an IP (`rclone serve webdav`) is one command. So plain HTTP is allowed to a private, link-local or loopback IP, a `.local` name or a name without a dot, through ATS's `NSAllowsLocalNetworking` (App Transport Security still blocks HTTP to anything else), and an address typed without a scheme defaults to `http://` there. Anywhere else Salem refuses HTTP before sending anything: credentials never cross the internet in clear text. The form warns that a local HTTP server is unencrypted. The server is expected to be reachable mostly on the local network; remote access (VPN, tunnel) is the user's choice and changes nothing in the app.
- `NSLocalNetworkUsageDescription` goes in Info.plist, because iOS asks for "local network" permission.

**LGPL plan for a future SMB backend (AMSMB2).** This is not legal advice.
1. Dynamic linking: declare the product `.dynamic` so `AMSMB2.framework` ships as a separate framework inside the bundle.
2. Notices: the LGPL-2.1 text and copyrights go in `THIRD_PARTY_NOTICES.md` and in an in-app *Settings > Licenses* screen.
3. Source and relinking: Salem is open source and pins the exact library version, so anyone can rebuild the app with a modified library. Any patch to libsmb2 gets published as a fork.

### D8. Sync strategy ✅

1. **Scope:** root folders selected per source.
2. **Change detection:** a recursive remote listing, `(relative path, size, modification date, ETag?)`, compared with the local manifest (`sync_entry`).
3. **`SyncPlanner` is pure and tested:** `(remote, local) → [download, re-download, delete, unchanged]`.
4. **Execution:** download to a temporary file, verify the size, compute its SHA-256 (CryptoKit, streamed), remux FLAC into MP4 and verify it (D2), then store it content-addressed (next item). The database is updated per file in a transaction. An interrupted sync resumes on the next run, because syncing is idempotent.
5. **Deduplication (content-addressed storage):** identical files are stored once, even when the selected source folders overlap (for example, playlists A, B and C on the server sharing tracks).
   - Local layout: `Application Support/Music/blobs/<sha256>.<ext>`. The extension stays so AVFoundation can infer the format. The hash is always the server file's, so a FLAC stored as `<sha256>.m4a` keeps the identity of the FLAC it came from, and a re-sync recognizes it without remuxing again.
   - After a download, if a blob with that hash already exists, the temporary file is discarded and the `sync_entry` just points to the existing blob. Otherwise the temporary file is moved atomically into place.
   - Deleting a remote path removes its `sync_entry`. A blob file is deleted only when no `sync_entry` references it anymore (reference counting in SQL), and only after the transaction commits.
   - A remote file that changed (size, mtime or ETag) is downloaded again. If the content is the same, nothing new is stored; if it's different, it gets a new blob and the old one is released.
   - "Identical" means byte-identical. Two copies with the same audio but different tags are different files and both are kept, because their metadata differs.
   - On launch, a sweep deletes blob files that no row references. It's a safety net for a crash between the commit and the file deletion.
   - Ceiling: a duplicate is still downloaded once before it is recognized, so this saves disk, not bandwidth. Upgrade path: if the server exposes a content hash (some WebDAV servers can put one in the ETag or a checksum property), the planner skips the download entirely.
6. **Data-loss guard:** local files are deleted only after a complete, error-free remote listing. A partial listing never deletes anything. A selected folder that lists no audio while files from it are stored counts as unlisted too: a disk that didn't mount on the server looks like an emptied folder. Emptied on purpose, the user removes it from the selection.
7. **Errors:** per-file retries with exponential backoff (3 attempts). An auth error stops the sync and asks for credentials. No network pauses it until `NWPathMonitor` reports a connection. A failed file is marked and the sync moves on. "Wi-Fi only" is on by default. The user can pause a server: its job and its background downloads stop, and nothing syncs it until it's resumed, even after a relaunch. Resuming downloads only what's left; a file cut short starts over (resume data could keep its bytes).
8. **Background:** a background `URLSession` (D7). A nightly `BGProcessingTask` while charging can come later.
9. **Storage:** excluded from iCloud backup (`isExcludedFromBackup`), and so is Documents, where music is copied in by hand: music would eat the user's iCloud quota; with free space checked before planning. Files keep the default *complete until first user authentication* protection, so CarPlay and the locked screen can read music and the database.
10. **Incremental scan:** only new blobs get their tags read.
11. **Credentials:** stored in the Keychain (`kSecClassInternetPassword`, accessible after first unlock) behind a thin wrapper over `Security.framework`.

### D9. Ready for more backends ✅ (outside the MVP)

```swift
protocol RemoteSource: Sendable {
    func list(_ path: RemotePath) async throws -> [RemoteEntry]   // name, isDirectory, size, modified, etag?
    func download(_ entry: RemoteEntry, to local: URL) async throws   // the whole entry: a kept download must match its version
}
```

Each backend is its own target (`SalemSourceWebDAV`, later `SalemSourceSMB`, ...), and depends only on `SalemCore`, where the protocol lives (D18): it can't reach the database, and it builds and tests without GRDB. `SalemSync` (planner and runner) depends on `SalemLibrary`, since the runner stores blobs and writes the manifest. The planner, runner, database and UI don't know which protocol is underneath, and the protocol also lets the runner be tested with a fake. Optional capabilities (system background downloads, OAuth for cloud drives) get added when the first backend that needs them arrives.

### D10. Playlists, rules and the queue engine ✅

Salem is playlist-oriented. A **playlist** has a source and its own rules:

```swift
enum PlaylistSource: Codable, Hashable {
    case folder(sourceID: SourceID, path: String)   // tracks under a folder of one source: the same path on two servers is two folders
    case album(id: AlbumID)            // an album, treated as an implicit playlist
    case custom                        // hand-picked tracks (after the MVP)
}

struct PlaybackRules: Codable, Equatable {
    var shuffle: Bool
    var repeatMode: RepeatMode         // .off | .all | .one
    var onReturn: ReturnBehavior       // .resume | .newCycle
    var includeSubfolders: Bool        // folder playlists only; default true
}
```

`includeSubfolders` is on by default, so a playlist on an artist folder (`Artist/Album 1`, `Artist/Album 2`) plays the whole artist. Inside one playlist, `TrackID` is the blob identity (D8), so a file duplicated in two subfolders appears only once.

Each playlist keeps its own queue state. It's a `struct`, a value type: assigning it copies it, like an immutable Clojure map.

```swift
struct QueueState: Codable, Equatable {
    var trackIDs: [TrackID]            // natural order (folder order, or disc/track)
    var order: [Int]                   // permutation of indices into trackIDs
    var position: Int                  // index into order
    var lastPlayed: TrackID?           // last track played in this playlist
    var elapsed: TimeInterval          // position inside the current track
}
```

Pure functions, as non-mutating methods that return a new `QueueState` (`SalemCore/QueueState.swift`): `next(rules:using:)` (nil when playback stops), `previous(rules:)` (nil when there's no track before), `setShuffle(_:using:)`, `jump(to:rules:)`, `reenter(rules:using:)`, `reconcile(with:rules:using:)`. `using:` is the injected random number generator.

Rules:
- **Turning shuffle on:** Fisher–Yates over all indices, with the current track moved to position 0 so the music doesn't jump.
- **End of a cycle with shuffle + repeat all:** a **new** random order, never a return to index 0 of the old one. If its first track is the one that just played, swap it with a random position in `1..<n`. With `n == 1` a repeat is unavoidable.
- **End of a cycle without shuffle, with repeat all:** back to the start. Here that's correct.
- **Repeat one:** the same track when it ends. A manual skip moves on, as repeat all would, and repeat one stays on. **Repeat off:** stop at the end, paused at the start of a new cycle (reshuffled with shuffle on), so play starts the playlist over. A skip on the last track does the same.
- **Previous:** in a track's first 3 seconds it goes back one; after them it restarts the track, as Apple Music does. On the first track of a cycle there's no track before it, so it restarts, except without shuffle and with repeat on: the natural order loops both ways, so it goes to the last track.
- **Jumping to a track** (tapping it): without shuffle, playback moves there. With shuffle, the track is moved to right after the current one and plays, so the cycle stays a full permutation and no unplayed track is skipped.
- **`lastPlayed`** is the last track handed to playback. It equals the current track except after a sync removed it, which is why it's stored.
- **Coming back to a playlist** follows `onReturn`. `.resume` keeps its order and position. `.newCycle` reshuffles, and the new cycle never starts with that playlist's `lastPlayed`.
- **Persistence:** saved on every track change. The elapsed time is saved every ~5 s, on every pause, on going to the background and when the audio session is interrupted. On launch, including a CarPlay-only launch, the last playlist played is restored paused at the exact second. Coming back to a playlist reconciles its saved queue with its current tracks before applying `onReturn`.
- **Reconcile after a sync:** removed tracks leave `order`, with `position` adjusted. New tracks join in natural order, or at random positions in the not-yet-played part when shuffle is on.
- **Tests:** an injected seeded RNG. The standard library has none, so we add a ~10-line SplitMix64. Property tests run 1,000 consecutive cycles and check that each is a full permutation whose first track differs from the previous cycle's last.

Rules are edited in a per-playlist settings screen (Phase 3). New playlists start from app-wide defaults.

### D11. CarPlay before the entitlement is approved ✅ (amended in Phase 6)

- On a device, signing with an unapproved entitlement fails. So `com.apple.developer.carplay-audio` is applied to simulator builds only: `CODE_SIGN_ENTITLEMENTS[sdk=iphonesimulator*] = Salem/Salem-CarPlay.entitlements`, set in `project.yml`. Once Apple approves it, the condition goes.
- **Amended in Phase 6:** the plan relied on *Simulator > I/O > External Displays > CarPlay*, but Xcode 27's DeviceHub, which replaced the Simulator app, shows no CarPlay window for a simulator. So Salem's CarPlay screens can't be seen until the entitlement is approved. The simulator-only entitlement stays: it costs nothing and builds the scene as it will ship. What doesn't need the entitlement is verified with DeviceHub's CarPlay Simulator and an iPhone over USB: the system's Now Playing for Salem (play, pause, previous, next, scrubbing, shuffle, repeat), the remote commands and the audio route, all logged as notices.
- **Audio:** CarPlay is one more output route. The app decodes as it always does, and iOS converts to the route's format. Over USB the route followed the file's sample rate (it switched to 44.1 kHz for a 44.1 kHz FLAC), so CD-quality files aren't resampled. Wireless CarPlay may differ, and no app can see its codec.
- **Templates:** a `CPTabBarTemplate` with three tabs of `CPListTemplate`: Playlists (the shelf, D20), Recent (what was played last, albums and folders included) and Albums (by artist A–Z, in sections with an index, or letters first when they don't fit one list). A tap plays the item as its `onReturn` rule says and opens Now Playing. Rows show the first cover, decoded at the car's size; a custom playlist's 2×2 cover stays on the iPhone. CarPlay lists cap their item count (`maximumItemCount`). No Folders tab: CarPlay tabs carry a title and an image, so it wouldn't be more compact, and it would need navigation by levels; folders on the shelf and in Recent cover it.
- **Now Playing:** `CPNowPlayingTemplate.shared` with shuffle and repeat buttons (their state is what `MPRemoteCommandCenter` publishes) and Up Next (D21): what plays next in the cycle, where a tap plays the track; reordering and removing stay on the iPhone.
- **Shuffle from the system:** CarPlay's shuffle button steps off, items, collections (albums), and asks for the step after the one published. Salem shuffles tracks only and publishes items when on, so a request for collections turns shuffle off.
- The entitlement is requested through Apple's CarPlay contact form for the App ID `me.bincat.salem`, and Apple adds it to the account as a managed capability.

### D12. ReplayGain ✅ (Phase 7)

- No ffmpeg: Salem only reads tags computed upstream, e.g. by `rsgain`. FLAC: `REPLAYGAIN_TRACK_GAIN` and `REPLAYGAIN_ALBUM_GAIN` Vorbis comments. M4A: freeform `----:com.apple.iTunes:replaygain_*` atoms (or under `org.hydrogenaudio.replaygain`). Every tag is already stored at import, so turning it on needs no rescan.
- Mode: album gain when the playlist plays in order, so an album keeps its quiet and loud songs; track gain when shuffled. Each falls back to the other when missing. Turning shuffle on or off applies from the next track: a jump in the middle of one would be heard.
- **Attenuation only, no preamp:** a negative gain lowers the track through a per-item `AVAudioMix`; a positive one plays at full volume. Raising a quiet track would need headroom (a preamp lowering everything) or a limiter, and Salem puts fidelity first. Modern masters ask for −7 to −10 dB, so positive gains are rare, mostly older or quieter masters. Peaks aren't read: attenuating can't clip.
- The mix is set on audio track 1 without loading the asset: Salem's FLAC-in-MP4 has that one track, and M4A files from iTunes and ffmpeg keep the cover as an atom, not a track. Audio in another track plays at full volume (`ponytail:` in `AVQueuePlayerEngine`; upgrade: store the audio track's ID at import).
- **Not over AirPlay:** the receiver plays the file itself (external playback) and skips the item's mix, so tracks play at full volume there (checked in Phase 9). Playing on the iPhone and sending the audio instead (`allowsExternalPlayback = false`) made the sound break up on a Mac receiver (D24).
- **One app-wide setting** (Settings › Playback, on by default), applied at once to the playing track to compare. Not a per-playlist rule: rules are copied when a playlist is created (D15), so turning it off later would mean editing every album and folder. The format details in Now Playing show the gain applied.
- Tagging a library changes each file's SHA-256: Salem downloads it again, its play count restarts (D17), and custom playlists keep the old entry, unavailable, without the retagged file. Best done before the first sync.

### D13. Tooling and tests ✅

- **XcodeBuildMCP** for agents: build, test, simulator control, screenshots and logs, without the Xcode GUI.
- **Swift Testing** (`@Test`, `#expect(a == b)`, parameterized `@Test(arguments:)`), the modern equivalent of Vitest or JUnit 5.
- One test target per module in `Packages/SalemKit/Tests/<Module>Tests`. Pure modules run with `swift test` on macOS. Anything that needs iOS (audio session, CarPlay) is verified in the Simulator or on a device, with documented steps; CarPlay with DeviceHub's CarPlay Simulator and an iPhone over USB (D11).
- `swift format` ships with the toolchain. Swift 6 with complete strict concurrency from day one.

### D14. Album identity ✅

- An album is the album artist (the artist when that tag is missing) plus the album title, trimmed and compared without case. Discs join one album.
- The key is computed in Swift (`Track.albumKey`) and stored as an indexed column: SQLite's `lower()` and `NOCASE` only fold ASCII, so "Éxitos" and "éxitos" would split. It is also the `AlbumID` an album playlist is saved under.
- The MusicBrainz album ID would be more exact, but it splits an album when only some of its tracks carry it. Two different albums with the same artist and title merge; that is accepted.

### D15. Preferences in `UserDefaults` ✅

- App-wide defaults for new playlists (the D10 rules) and view preferences (list or grid, the accent color) are preferences, not library data, so they live in `UserDefaults` (`@AppStorage` in views). A new playlist copies the defaults when it is created; changing them later doesn't change existing playlists.

### D16. Covers ✅

- At import, only JPEG, PNG and HEIC are accepted, with a pixel limit. Two copies are stored: one downsampled to at most 1,500 px (Now Playing, the lock screen) and a 600 px thumbnail (lists and the grid: a two-column grid cell is ~190 pt, ~570 px at 3×). The original is not kept: it stays in Documents or on the server.
- Both copies are JPEG (quality 0.85), re-encoded even when the original is a small JPEG: that drops its metadata (EXIF can carry a location) and CMYK color. ImageIO writes JPEG everywhere and decodes it fastest. WebP and JPEG XL can be read but not written without a library. HEIC and AVIF would be smaller, but covers are a rounding error next to the audio, and HEIC encoding isn't dependable in the Simulator.
- Files: `artwork/<id>.jpg` and `artwork/<id>-thumb.jpg`, where the id (`track.artworkID`) is the SHA-256 of the embedded image, so each cover is converted once per album.
- Cells decode the thumbnail at their display size, off the main thread, only while on screen (lazy containers), so scrolling doesn't depend on library size.

---

### D17. Play counts ✅

- A play is counted per track (per blob), once per listen: when the track ends, or once half of it has played (checked every 5 seconds while playing and when leaving the track). Repeat one counts each time around.
- An album's or a folder's plays are the sum of its tracks', wherever they were played from (an album's tracks played from a folder count for the album). "Most Played" sorts the Albums and Folders shelves by it; Playlists stay latest played first.
- Limits accepted: a retagged file is a new blob and starts at zero; the halfway mark is a position, so a seek past half counts, and a track resumed past half after a relaunch counts again.

### D19. Folders hidden from albums ✅

- Playlists kept as folders (`Playlists/City Pop/…`) would make an album of each song in them, filling Albums and artists with one-track albums. Any folder can be hidden from albums by hand, from its menu in Folders ("Hide From Albums"); its subfolders go with it, and a whole source can be hidden from its top folder.
- A track forms no album when every copy of it (D8: one blob, several paths) is under a hidden folder. A song also stored under its album's folder stays in that album. Hidden tracks still play in their folders and are found by search; only albums and artists leave them out.
- Marked by hand, not by a folder name convention: no name to learn, and any layout works. Stored in the `hiddenFromAlbums` table (source, path), checked by every album and artist query.

### D20. The Playlists shelf shows what was added ✅

- Playing a folder or an album still makes it a playlist with its own rules and queue (D10), but it doesn't show on the Playlists shelf: an album describes itself, and an artist's folder played once isn't a playlist anyone chose. The shelf shows custom playlists and the folders added from their menu in Folders ("Add to Playlists"), the latest played first.
- "Remove From Playlists" takes one off the shelf and keeps its rules and queue: coming back to it still follows `onReturn`. This replaces the "forget a played playlist" candidate.
- Stored as `playlist.listed` (migration `v4`): folders played before it stay listed, albums leave. It isn't a property of the `Playlist` value, so a copy held while it plays can't write it back stale.

### D21. Up Next edits the playing cycle ✅

- Up Next (from Now Playing) lists what plays after the current track in this cycle, in order, with the playlist's shuffle and repeat. A tap plays a track now (D10 jump). Tracks can be reordered and removed there, and "Play Next" on a track of the playing playlist moves it to right after the current one.
- Edits stay inside the playlist's own queue and keep each cycle a full permutation (D10): a removed track counts as played this cycle, and a track played already that is played next leaves its earlier slot. They're saved with the queue and last until the cycle ends: the next cycle is the natural order again, or a new shuffle. A change to the playlist's tracks (a sync, a reorder) reconciles the queue and, without shuffle, drops them too.
- Not a separate queue: playing tracks from outside the playlist next, as Apple Music's queue does, would need state of its own across the engine, "previous", play counts and restoring at launch. Up Next within the cycle is enough.
- Up Next also lists the History: what played earlier in this cycle, above the current track, where the sheet opens. A tap plays one again; Play Next brings it back after the current one, leaving its earlier slot. Tracks removed from Up Next show there first, so Play Next undoes a removal.
- A shuffled playlist's screen lists its tracks in the order they play, when that order is known: the playlist is playing, or it resumes its saved queue (a new cycle on return would draw another). Played tracks are dimmed. A folder then lists every track it plays, subfolders included, each with its subfolder under the title; a custom playlist only removes in Edit, since its own order isn't what's shown (reordering the cycle is Up Next's). Its 2×2 cover is the first four covers of its cycle, so it changes with each shuffle.

### D22. Least played first ✅ (Phase 8)

- A per-playlist rule under Shuffle (and its default in Settings), off unless turned on: each new random order favors the tracks played least. Every cycle is still a full permutation (D10), so over time every track plays as often; the rule only decides what comes first, which matters in a long playlist that's rarely finished and with a new cycle on return.
- The weighting is Efraimidis–Spirakis: each track draws `u^(1/w)` and the order goes by it, highest first, with `w = 1 / (1 + its plays above the least played's)`. A track never played comes before one played 9 more times in ~91% of orders. Counted relative to the least played, a playlist played evenly shuffles evenly. Without the rule, Fisher–Yates as before.
- Plays are the app-wide counts of D17, not per playlist: they already hold the listening history, a song heard often was heard wherever it played, and playlists overlap (an artist folder, its albums as folders, the album, a custom playlist), so per-playlist counts would split the same listening thin.
- Only one direction: "most played first" feeds itself (what comes first is played more, so it comes first even more). A Most Played playlist covers favorites instead.
- When the track that ended a cycle comes first in the next, it moves to a random later slot and the rest keep their drawn order, so the next least played takes its place (a swap would put any track first).
- Applies to each new order: turning the rule on or off while shuffled draws one at once, as turning Shuffle on does (from the current track; Up Next's edits go). Tracks added by a sync join the cycle at random (D10) and are weighted from the next order.
- Pure and testable: `QueueState` takes the counts; the controller reads them only when a new order is drawn. Tests check full permutations with the counts, and the effect over 2,000 seeded orders.

### D23. Most Played ✅ (Phase 8)

- An automatic playlist, first on the Playlists shelf as soon as anything was played; the one exception to D20, since it can't be added by hand. Its screen picks the period: Last 7 Days, Last 30 Days or All Time, remembered (D15). The shelf and CarPlay show the period playing, else the one picked last.
- Rolling windows, so a week doesn't start empty each Monday. The periods count the dated plays (`play`, migration v6); All Time counts every play (`trackPlay`), those from before dates were kept included.
- The 100 tracks played most, then the latest played on a tie: that ranking is its natural order. Each row shows its rank and its plays. A fixed number, no setting.
- One playlist per period (`PlaylistSource.mostPlayed(period:)`), each with its own rules and queue, so switching periods doesn't touch what plays. The ranking is read when the screen opens and when the playlist is played again; its queue follows it as a folder's follows a sync (D10 reconcile), not on every play, which would move it all the time.
- It feeds itself: listening to it adds plays to its tracks. They're real listens, so that's expected.

### D24. Visualizer ✅ (Phase 9)

- A spectrum and an oscilloscope drawn on the GPU in Now Playing, in place of the cover. The cover and each visualizer are pages: swiped sideways, with dots that show there's more, or picked in the cover's context menu; the page is remembered (D15). Not a bottom-bar button: that bar holds ways out (AGENTS.md, Now Playing layout), and the visualizer is another face of the cover. Swiping doesn't skip tracks, as some players do: the dots say these are pages. Not in CarPlay: its templates take no custom views. With Reduce Motion the cover stays.
- **Samples:** a read-only `MTAudioProcessingTap` on each item's `AVAudioMix`, the same mix ReplayGain sets (D12). It reads the decoded audio and changes nothing, so fidelity and gapless playback are untouched (checked in the spike). Its callback runs on a real-time thread: it copies into a ring buffer through `Atomic` (the standard library's `Synchronization`), with no allocation and no lock.
- **In sync with what's heard:** each block is stored with its time in the track, and every frame draws the samples at the player's `currentTime()`. The output's latency (Bluetooth) is then the player's to account for, not ours.
- **Not over AirPlay:** there the player hands the item to the receiver (external playback), which plays the file itself, so the tap gets nothing; the visualizer shows the cover and the playing mark an animated symbol while the audio session routes to AirPlay (the player's `isExternalPlaybackActive` is about video and stays false). Playing locally and sending the audio instead (`allowsExternalPlayback = false`) was tried and dropped: the system decodes ~30 s ahead in bursts, and the sound broke up on a Mac receiver. The receiver shows no cover either (a remuxed FLAC carries none, D2); handing it over in `AVPlayerItem.externalMetadata` didn't show it on a Mac, for FLAC or M4A with an embedded cover, so it was dropped too.
- **Spike results (iPhone 16 Pro Max, debug build, 48 kHz):** the tap decodes ahead of what's heard by 0.13–0.21 s on the speaker (iOS reports 0.015 s of output latency) and 0.36–0.46 s on Bluetooth (0.23 s): a sawtooth, as it decodes in blocks of ~0.1 s, never behind. A level meter from the samples at `currentTime()` follows the music by eye on both. The callback costs ~0.05% of real time with the mono mixdown in `vDSP` (a plain Swift loop cost ~8% in a debug build). A gapless album with ReplayGain on plays without a gap, and turning ReplayGain on or off mid-song (the tap kept) makes no click. On a wired USB DAC the tap is as on the speaker. When a route change pauses playback (Bluetooth off), the samples at the position come back on play. CarPlay waits for the entitlement (D11).
- **Analysis:** a Hann window and a real FFT with Accelerate (`vDSP`) on 2,048 samples (~43 ms at 48 kHz); log-spaced bands from 40 Hz to 16 kHz in dB, each at its loudest bin, so a pure tone reads its own level. Bands rise at once and fall 40 dB a second. A tilt of 4.5 dB an octave around 1 kHz lifts the treble: music has less energy up high, and without it the top bands barely moved. Tested with generated tones.
- **Drawing:** `TimelineView` + `Canvas` (Metal underneath), at 60 frames a second unless Settings says otherwise (measured on an iPhone 16 Pro Max at 60: ~30% GPU busy, the glow ~5 points of it; 120 doubles the work), under a Metal shader of our own (`[[stitchable]]`, `.layerEffect`, Phosphor.metal): a glow in each point's own color and optional CRT scanlines, in one pass. It needs Xcode's Metal Toolchain, a separate download (README, CI). No trails: they need the previous frame, so an `MTKView` of our own instead of `Canvas`. Our own designs, in the spirit of the classic desktop players, never their skins or presets.
- **The playing mark follows the music too:** four bars from the same analysis (four bands, 20 frames a second) in place of an animated symbol, in track rows and on tiles.
- **Block times stray:** on an iPhone, after the screen had been locked, each block's time was off its frame count by up to ~7 ms (−195 and +317 samples at 44.1 kHz, ~12 times a second), and stayed so after relaunching the app. The tap moves its anchor only past 20 ms (a seek), so it doesn't lose what it just wrote; off by that little, the drawing is still in time.
- **Costs little while not seen:** the tap returns at once while no visualizer or playing mark is shown, and nothing draws. "Shown" as SwiftUI counts it (`onAppear`/`onDisappear`): a playing mark under the Now Playing sheet, or any of them with the screen locked, still counts, so the tap keeps copying there (~0.05% of the CPU); drawing stops with the screen locked.

### D25. Listen without downloading: an on-play cache ✅ (Phase 10)

- A source's tracks can be in the library without being stored. Playing one downloads it whole, remuxes it (D2) and plays it; the next tracks in the queue are fetched ahead. Seeks stay exact and albums gapless.
- Each selected folder is kept downloaded (D8 as before) or on demand: a toggle per folder in Sources, "Keep Downloaded", off for a folder added from now on; folders chosen before this phase stay downloaded, so an update changes nothing.
- Played tracks stay in a cache whose size the user sets, as YouTube Music does: 1, 5, 10, 25 or 50 GB in Settings › Sync, with what it holds now. Bytes, not songs: the disk is what runs out, and a song takes 5 to 150 MB. Whatever its size, the cache leaves 2 GB free on the device, so a 50 GB cache on a phone with 10 GB free stops at 8.
- **Eviction, per track:** when the cache is full, the track listened to least recently goes first (`trackPlay.lastPlayedAt`, one row per track; clearing the dated history wouldn't empty the cache); a track downloaded but never listened to (skipped, or fetched ahead) goes before any listened to, the oldest download first. Never evicted: the track playing, the next two queued, and folders kept downloaded. An album can be left in part offline; accepted. No pinning of playlists or albums: keeping a folder downloaded covers it, and pinning comes back only if it's missed.
- **Download on Wi-Fi Only covers playing on demand too:** one toggle, as the server is rarely reachable away from home without a VPN (D7). Away from Wi-Fi with it on, or offline, tracks not cached are dimmed and skipped.
- **No real streaming:** it would need a server that serves chunks, or our muxer writing fragmented MP4 as bytes arrive and seeking by byte ranges, and Salem has no server of its own. Dropped.
- **Identity:** D8 knows a file by its SHA-256, which isn't known until it's downloaded. A track never downloaded gets a provisional ID from where it is (`~<sourceID>/<path>`), with a `blob` row marked not stored; its first download renames that ID to the SHA-256 everywhere it's referenced (`blob`, `track`, `syncEntry`, `playlistTrack`, the saved queues' JSON), in one transaction, and the playing queue in memory through a pure rename. Plays need nothing: a track plays only once downloaded, so its plays are always counted under its SHA-256 (D17, D22, D23 unchanged). The rename happens where every import ends (the scanner's, for a sync and for Documents), so any download of a provisional path promotes it. Two paths with the same content show as two tracks until both are downloaded, then merge as D8 does: a custom playlist holding both keeps the one placed first, a queue the one first in its cycle (the playing one, if either is). The tags are read again from the downloaded file, in case it changed since its header was read. An evicted track keeps its `blob` row and its SHA-256, so evicting deletes only the file, never its plays (the `blob` cascade); outside the queue of sync jobs, evicting deletes no row at all, as a sync drops a renamed file's path before pointing the new one at its blob. A file renamed on the server in a folder on demand loses its plays, though: its new path is read as a new provisional track and its blob goes at the sync's sweep (ponytail: keep orphan blobs that have plays for a while, if it's missed). A sync that downloads a provisional track of the queue (Keep Downloaded turned on, say) is followed by the player as each track comes up, not only when the sync ends. Considered and dropped: a local track ID apart from the content (rewrites every `blobID` and splits D8's shared files into separate tracks) and an alias table read on every query (a join forever for a one-time event).

### D26. Audio formats: one type per format ✅ (Phase 11)

- Today three places decide by the file's extension: `audioFileExtensions` (SalemCore; the scanner and the planner filter by it), `BlobStore.store` (how a file is stored) and `TrackMetadata.reading` (tags from ranges, D25). Everything after them already ignores the format: `TrackMetadata` names tags as Vorbis comments, so `Track`'s columns, ReplayGain (D12), albums (D14) and lyrics (D27) never see it.
- Each format becomes one type in SalemLibrary, and a list of them replaces the three switches:

```swift
protocol AudioFileFormat {
    static var extensions: Set<String> { get }
    /// Tags, cover and format from ranges of the file, without its audio (D25).
    static func metadata(size: Int64, read: (Range<Int64>) async throws -> Data) async throws -> TrackMetadata
    /// The file the player plays (a clone, a remux or a lossless encode), verified; its metadata and extension.
    static func store(_ original: URL, at destination: URL) async throws -> (metadata: TrackMetadata, fileExtension: String)
}
```

  Adding a format is one file, one line in the list, its fixtures (`make fixtures`) and its tests. `audioFileExtensions` moves to SalemLibrary, derived from the list: SalemCore can't see the formats, and SalemSync already depends on SalemLibrary.
- **Tag systems apart from file formats:** MP3, WAV and AIFF all carry ID3v2, so one ID3 reader of our own serves the three (v2.3 and v2.4, text encodings, `TXXX` for ReplayGain, `APIC` covers, `USLT` lyrics), mapped to Vorbis names as the iTunes atoms are. Our own for D3's reason: every frame, not what AVFoundation chooses to expose.
- **Native only, no ffmpeg:** AVFoundation plays and decodes; our parsers read the tags.

| Format | Stored as | Tags |
|---|---|---|
| FLAC | remuxed into MP4 (D2), as today | Vorbis comments, our parser (D3) |
| M4A (AAC, ALAC) | cloned, as today | iTunes atoms through AVFoundation |
| WAV, AIFF | as they are (`blob.fileExtension` already holds the extension: no migration) | the `id3 ` chunk, else WAV's RIFF `INFO` |
| MP3 | decided by a spike | ID3v2 |

- **WAV and AIFF** are PCM: exact seeks and gapless natively. Read by ranges, their chunks are walked by their headers, as an M4A's boxes are; an `id3 ` chunk after the audio is a second range. They take about twice FLAC's space: encoding them losslessly to ALAC at sync is left for when space bites (a `ponytail:` where they're stored). A float WAV couldn't go to ALAC anyway.
- **MP3:** a VBR file may seek approximately, and gapless needs the encoder's delay and padding (the LAME header). The spike, with D2's tools (seek tap, split tones), first tries playing it as it is with precise timing (`AVURLAssetPreferPreciseDurationAndTimingKey`), then remuxing it into MP4 with an edit list from the LAME header, as D2 did for FLAC. Read by ranges: ID3v2 states its size in its header, and the first frame's Xing or VBRI header gives the length.
- Out of scope: Ogg Vorbis, which iOS doesn't play natively.

### D27. Lyrics: embedded only ✅ (Phase 11)

- From the file's own tags, already stored whole in `track.tags`: FLAC's `LYRICS` (or `UNSYNCEDLYRICS`), M4A's `©lyr` (already mapped to `LYRICS`), ID3's `USLT` (D26). No migration.
- Lines with LRC timestamps (`[01:23.45]`) show synced: the current line follows the track's time. Anything else shows as plain text.
- Opened from Now Playing's bottom bar (a way out, AGENTS.md): a sheet on the iPhone, a side panel where there's width (Phase 13).
- **No online lookup** (LRCLIB and the like): lyrics belong to their publishers whatever the service's license, so it's a gray area for the App Store; and the service would learn what's played.

### D28. Localization ✅ (Phase 11)

- String Catalogs in the app target: `Localizable.xcstrings`, and `InfoPlist.xcstrings` for the permission texts. English is the source, Spanish the first translation.
- SalemKit holds no UI text: it returns values (an enum for why a download is blocked, say) and the app words them, so there's one catalog. The text SalemKit makes today (errors' `LocalizedError`, import failure reasons saved in `importAttempt.reason`) is checked one by one.
- Translators don't need Xcode: `make strings-export LANG=<code>` writes an XLIFF (`xcodebuild -exportLocalizations`) and `make strings-import` reads it back, which also suits Weblate or Crowdin later. The README explains adding a language.

### D29. Subsonic and OpenSubsonic as the second backend; no server of our own ✅ (Phase 12)

- Navidrome, Gonic and others already index a library and serve it; a server of our own would compete with them for years. Salem talks to them instead, as one more `RemoteSource` (D9, D18): `SalemSourceSubsonic`.
- `getIndexes` and `getMusicDirectory` browse the server's folders, so folder playlists (D10) work as with WebDAV. `download` returns the original file (never `stream`, which may transcode), so D2, D8 and D25 hold.
- Tracks on demand (D25) take their tags and covers from the API (`getSong`, `getCoverArt`), with no ranged reads; the file's own tags replace them once downloaded (D3: every tag).
- Auth: a token and salt (`md5(password + salt)`), or OpenSubsonic's API key where the server offers it; secrets in the Keychain; HTTPS, or plain HTTP to the local network only (D7).
- Several clouds behind one source (Google Drive, Dropbox, OneDrive, a disk): rclone's `union` remote served as WebDAV, documented in `docs/webdav-server.md`. Each user's own credentials stay on their own server, so Salem needs no OAuth app review and no Google security assessment.

### D30. iPad, Mac and Apple Watch ✅ (Phases 13–15)

- **iPad:** the same app (`TARGETED_DEVICE_FAMILY` 1,2). Layouts follow size classes, not the device: a sidebar where there's width, tabs where there isn't, so a foldable iPhone and iPad windows need nothing more. The iPad takes every orientation and window size (iPadOS 26 deprecated `UIRequiresFullScreen`); the iPhone stays portrait.
- **Mac:** a native SwiftUI app from the same target (XcodeGen's `supportedDestinations`), not Mac Catalyst, which reads as a large iPad: menus, keyboard shortcuts and windows as a Mac app has them. macOS 27, so Apple silicon only. SalemKit already builds and tests on macOS; iOS-only code (`AVAudioSession`, CarPlay, UIKit) stays behind `#if os(iOS)`. Music comes from Sources as on the iPhone (D8 unchanged), not from a local folder read in place: the library lives on the user's server.
- **Bit-perfect on the Mac** (spike): iOS follows the file's sample rate (Phase 6's logs), but macOS keeps the output device's rate and resamples. A player for a DAC sets the device's nominal rate per track (`kAudioDevicePropertyNominalSampleRate`); a change of rate between tracks costs a gap, accepted.
- **Apple Watch:** a remote for the iPhone through WatchConnectivity: Now Playing (play/pause, previous, next, shuffle, repeat) and the Playlists shelf to start one. No playback or music on the watch. watchOS's own Now Playing already controls Salem with no code; the app adds shuffle, repeat and choosing what plays.
- Minimum versions with D1: macOS 27, watchOS 27.

## 3. Phases

Ordered by dependency. Every step ends with something verifiable and a proposed commit message.

### Phase 0: Scaffolding
- [x] AGENTS.md, CLAUDE.md, README.md, .gitignore, this plan.
- [x] `brew install xcodegen xcode-build-server`; register XcodeBuildMCP.
- [x] `project.yml` (iOS 27, Swift 6, background audio, `me.bincat.salem`), `Config/Shared.xcconfig`, a gitignored `Config/Local.xcconfig` for the team.
- [x] `Packages/SalemKit` with empty targets and one smoke test.
- [x] A minimal SwiftUI app that launches. `.swift-format` config. VS Code: `xcode-build-server config` for SourceKit-LSP.
- **Verify:** `xcodegen && xcodebuild build ...` succeeds; the app launches on the iPhone 18 Pro simulator; `swift test --package-path Packages/SalemKit` passes.

### Phase 1: Engine spike + pure queue logic
- [x] **D2 spike:** a throwaway screen that plays FLAC through `AVQueuePlayer` and checks criteria 1–4 (tone files generated with `afconvert`; real albums copied in through the Files app). Native FLAC failed; FLAC-in-MP4 passed (D2).
- [x] `SalemCore`: `PlaylistSource`, `PlaybackRules`, `QueueState`, the queue functions, SplitMix64.
- [x] Unit tests + property tests (D10).
- **Verify:** spike results written into D2; `swift test` green.

### Phase 2: Local playback (MVP part 1)
- [x] Getting music in before sync exists: `UIFileSharingEnabled` + `LSSupportsOpeningDocumentsInPlace`, so you copy folders with Finder or the Files app; on the Simulator, `make sim-music MUSIC=<folder>`.
- [x] `SalemLibrary`: GRDB schema and migrations, FLAC metadata parser + fixtures, M4A via AVFoundation, artwork cache, scanner. The scanner mirrors Documents: a file deleted there leaves the library. M4A files are cloned into the blob store (APFS clones share disk blocks); FLAC files take twice their size while the original stays in Documents.
- [x] FLAC → MP4 muxer (D2): walk the FLAC frames, write `ftyp` + `moov` (`fLaC`/`dfLa`, exact sample table) + `mdat`; verify against `STREAMINFO`'s MD5. Tests with tiny generated fixtures, including a last frame shorter than the rest. Imported FLAC files are remuxed by the scanner.
- [x] `SalemPlayback`: `AVAudioSession(.playback)`, `PlaybackEngine` (AVQueuePlayer, or the fallback per the spike), `MPNowPlayingInfoCenter`, `MPRemoteCommandCenter`, persistence and restore from the `AppDelegate`. Each folder played becomes a playlist with its own rules and saved queue (D10).
- [x] Minimal UI: folders → tracks → Now Playing, with a mini player and pull to refresh (rescans Documents). Tapping a track plays its whole folder (subfolders included) from that track.
- **Verify:** plays in the background and responds to the lock screen and Control Center (on a device). Force-quit and relaunch: same track, same second. A remuxed FLAC seeks exactly and plays gapless (D2 method).

### Phase 3: Library and playlists
- [x] Folder playlists, an albums view (D14), FTS5 search, thumbnails (D16).
- [x] Library screens as a list (small cover on the left) or a grid (large covers), remembered per screen (D15). Tabs: Library (Playlists, Albums, Folders, and search), Sources (how to copy music in, until Phase 4), Settings. The mini player sits above the tab bar.
- [x] Per-playlist settings screen (rules from D10, `includeSubfolders` included) and app-wide defaults (D15). Play says Resume when the playlist picks up where it was left.
- [x] Performance check with a synthetic 20,000-track database (`make bench`, `make run-synthetic`, `make device-synthetic`, which also writes a cover per album). On an iPhone, scrolling 1,578 albums as a grid of covers is smooth and search keeps up with typing; in release on a Mac, the worst search takes 29 ms and the album list 19 ms. In the Simulator, memory stays flat after the first pass through the grid: covers are released off screen.
- Left from the Phase 2 review:
  - [x] Limit cover formats and pixel size at import; store a downsampled copy with the thumbnails (D16).
  - [x] `jump` with shuffle on a queue that hasn't started doesn't skip its first track.
  - [x] Reconcile the playing queue with the library after each scan.
  - [x] Remember files that failed, so they aren't decoded again on every activation (pull to refresh retries them).
  - [x] Delete vanished paths in chunks: not needed. Apple's SQLite allows 500,000 variables (measured on macOS and the iOS Simulator, SQLite 3.54), far above any library.
  - [x] A faster CRC-16 (slicing-by-8 between 0xFF bytes found with memchr: about 4× faster) and three imports in parallel (3× faster for M4A; FLAC gains little, as AVFoundation decodes one file at a time per process). A file in flight when the app stopped is retried alone, so a second stop names the culprit.
  - [x] Native FLAC with neither length nor MD5: the original is decoded with AudioToolbox (`ExtAudioFile`), which opens it sample-exact where AVFoundation can't (-12780). The remux is still decoded with AVFoundation, the reader that plays it.
- Adjustments before Phase 4:
  - [x] An album's artist opens their albums.
  - [x] List or grid as a segmented control showing the current one.
  - [x] Sort Albums by artist or title (A–Z, Z–A) or Most Played (D17), and Folders by name or Most Played; remembered per shelf (D15).
  - [x] An A–Z index on the right of Albums and Folders (30 or more, sorted by name): the letter under the finger is magnified, letting go scrolls there. Digits and symbols under #, other scripts (Cyrillic, Japanese…) under a last globe entry.
  - [x] A play button on every album, folder and playlist tile (the one playing keeps its mark); a long press offers Play and Shuffle.
  - [x] The tab bar shrinks while scrolling down and is hidden on album and folder screens; the mini player is larger.
  - [x] Covers full screen with pinch to zoom, from Now Playing and album and folder screens.
- **Verify:** smooth scrolling and instant search with 20,000 tracks; changing a playlist's `onReturn` changes what happens when you come back to it.

### Phase 4: WebDAV sync (MVP part 2)
- [x] `RemoteSource`, `SyncPlanner` + tests, `SyncRunner`, Keychain wrapper.
- [x] `SalemSourceWebDAV`: `PROPFIND` listing, background `URLSession` downloads.
- [x] UI: add a server, browse it, pick folders, see progress and errors.
- [x] Docs: a minimal WebDAV server example (Docker + TLS): [webdav-server.md](webdav-server.md).
- [x] Playlist folders: a folder hidden from albums (and its subfolders) doesn't form albums; a track also stored under an album folder stays in its album (D19).
- **Verify:** against a real server: initial sync; add, change and delete a file on the server, then re-sync; sync two overlapping folders and check that shared files are stored once and survive deleting one of the folders; cut the network mid-sync; lock the phone during a long sync.

**→ MVP complete.**

### Phase 5: Custom playlists
- [x] The Playlists shelf shows custom playlists and folders added by hand; playing a folder or album adds nothing, and "forget" is Remove From Playlists (D20). Each tile reads "Playlist" or shows its folder.
- [x] Create, rename and delete custom playlists; Add to Playlist (New Playlist… first) on albums, folders, playlists and tracks; swipe to remove and Edit to reorder, with the playing queue following. A track whose file left this iPhone stays listed.
- [x] Play controls follow playback: Pause while a playlist plays, Resume once paused; a shelf's playing mark pauses it. No Stop.
- [x] Playlist covers: a 2×2 grid of the first four different album covers, else the first one; a custom playlist without covers shows its name on the accent color.
- [x] Up Next (D21): reorder, remove and Play Next within the playing playlist's cycle, saved with its queue until the cycle ends.
- [x] Now Playing layout (AGENTS.md): title, artist (a link to their albums) and album; the format beside the scrubber, its source and path in the details; shuffle and repeat in the transport row; Up Next, AirPlay and a menu (Add to Playlist, Go to Album, Go to Artist) in a bottom bar. No volume slider.
- [x] Search lists at most 10 of each kind.
- Moved out: shuffle by plays (Phase 8).
- **Verify:** a custom playlist keeps its order across restarts and syncs; an Up Next edit survives adding a track to a playlist and changing the rules, and ends with the cycle; deleting the playing playlist stops playback.

### Phase 6: CarPlay
- [x] Before the templates: the engine reports an advance it heard late, and every command handles a pending advance first, so an Up Next edit or a skip right as a track ends applies to the track playing.
- [x] Simulator-only entitlement and the CarPlay scene (D11). A CarPlay-only launch restores the queue from the `AppDelegate`, and any pause saves the second at once, so a car switched off keeps the position.
- [x] Shuffle and repeat in `MPRemoteCommandCenter`. Every remote command and every change of audio route is logged as a notice, which the device keeps, to diagnose a car's buttons.
- [x] Previous on the first track of a cycle goes to the last one with repeat and no shuffle (D10).
- [x] Tabs Playlists, Recent and Albums; Now Playing with shuffle, repeat and Up Next (D11).
- [ ] Once Apple approves the entitlement: see Salem's CarPlay screens (tabs, covers, playing marks, Up Next; one tap on shuffle or repeat changes it once), launch the app only from CarPlay and check the queue and position, then drop the `[sdk=iphonesimulator*]` condition.
- **Verify:** with DeviceHub's CarPlay Simulator and an iPhone over USB, Salem in the car's Now Playing: play, pause, previous, next, scrubbing, and shuffle and repeat changed from either side. Done. In a car, previous from the steering wheel goes back a track: a report from before this phase didn't reproduce in CarPlay Simulator, and the log shows which command arrives.

### Phase 7: ReplayGain (D12)
- [x] `ReplayGain` in `SalemCore`: the track and album gains from the stored tags (rsgain's format, with or without a sign, a decimal comma), turned into a volume that only attenuates.
- [x] The engine plays each item at its own volume (`AVAudioMix` on track 1) and can change the playing one's.
- [x] The controller picks album gain in order and track gain shuffled.
- [x] A ReplayGain toggle in Settings › Playback, applied at once; a ReplayGain row in the format details.
- [x] Each track's format is logged next to the audio route, to see in a car whether iOS resamples (wireless CarPlay ran at 48 kHz with 96 and 192 kHz files).
- [x] A gapless album with ReplayGain on, listened through on a device: every item now carries an `AVAudioMix`, and one may follow a track without (untagged). No gap (checked in Phase 9's spike).
- **Verify:** on an iPhone, albums tagged by rsgain: the format details show the album's gain (−10.06 dB on a modern master) and turning the setting off makes it louder at once. Done.


### Phase 8: Shuffle by plays
- [x] History in Up Next, and a shuffled playlist's screen in the order it plays (D21).
- [x] Each play kept with its date (migration v6).
- [x] Least Played First (D22): a rule under Shuffle and its default in Settings.
- [x] Most Played (D23): the top 100 of the last 7 days, 30 days or all time, first on the Playlists shelf.
- [x] A shuffled playlist's 2×2 cover follows its cycle.
- [x] Find in a playlist: a search button in the top bar (before Rules and ···) of a folder, album, custom playlist or Most Played. It matches title, artist, album and, in a folder, the subfolder, across every track the folder plays; the list keeps its order, and a custom playlist doesn't reorder while searched.

### Phase 9: Visualizer (D24)
- [x] **Spike, on an iPhone, no UI beyond a debug readout:** a read-only tap on every item's mix. Measure: a gapless album with ReplayGain on still plays without a gap or click (this also closes Phase 7's last check); the tap receives audio on the speaker, wired and Bluetooth headphones, AirPlay and CarPlay; the time it reports matches `currentTime()` once the output's latency is accounted for; setting or clearing the mix on the playing item doesn't glitch; CPU with the tap on. Results go into D24.
- [x] `SalemPlayback`: the tap and its lock-free ring buffer of samples stamped with their time in the track; on only while something reads it (`AudioTap.reading`).
- [x] The analysis (`vDSP` FFT, log bands, falling peaks), with tests on generated tones: `Spectrum`.
- [x] Oscilloscope with `TimelineView` + `Canvas` (triggered on a rising zero, frozen while paused), as a page beside the cover, also picked in its context menu; Reduce Motion keeps the cover.
- [x] The playing mark (`PlayingIndicator`): four spectrum bars instead of an animated symbol.
- [x] Spectrum, as another page: 32 bars of rounded segments lit green, yellow and red by height, as old hi-fi meters.
- [x] Over AirPlay (no samples), the visualizer's pages show the cover and the playing mark is an animated symbol.
- [x] A Metal shader (glow, scanlines) and Settings → Visualizer: a live preview of each visualizer over its settings (both: frame rate, 30 or 60 fps, 60 by default, or 120 where the screen can; oscilloscope: wave size, line width, glow, scanlines; spectrum: bars, segmented bars, scanlines, sensitivity). Trails left out (see Drawing).
- **Verify:** on an iPhone, the bars follow the music in time on the speaker and on Bluetooth headphones; a gapless album stays gapless; battery and frame rate stay steady with the screen on; with the screen locked, playback uses no more than on `main` (every item now carries the tap's mix). Checked on an iPhone 16 Pro Max, 45 s locked on the same album: the app and the system's audio processes together 16.3% of a core against 14.9% on `main`, one run each, so within noise or close to it.

### Phase 10: Listen without downloading (D25)
- [x] Settings rewritten as a list of rows, each opening its own screen: Playback (the default rules, then ReplayGain in its own section), Sync (Wi-Fi only; this phase's cache later), Visualizer (as today); then Appearance inline, and About last: version, source code, license, privacy policy, acknowledgements (`THIRD_PARTY_NOTICES.md`). Moved here from Phase 12: the acknowledgements and `docs/privacy.md` (English and Spanish, every claim checked against the code), served by GitHub Pages, deployed from `/docs` on `main` (no workflow; CI stays on pull requests and releases). Its URL never moves once published.
- [x] Identity (D25): provisional IDs, `blob.stored` (migration v7), the rename on first download and `QueueState`'s rename, with tests. An evicted blob downloaded again gets its file back and keeps its row. "Available" stays "has a track row": a track out of reach is skipped as it comes up, not left out of the queue.
- [x] The library without the files: tags and covers from the start of each file through HTTP `Range` (FLAC's metadata blocks come first; an M4A's `moov` may be at the end, a second range). The `RemoteSource` contract grows a ranged read. `TrackMetadata.reading`: a FLAC's start doubles until its metadata ends; an M4A's top-level boxes are walked by their headers to the `moov`, which AVFoundation reads from a sparse file holding only the start and the `moov`, so both go through the same parsers as a downloaded file. WebDAV refuses a server that answers a range with the whole file (`200`), dropping it at the status. A fragmented M4A (DASH downloads) keeps its durations in fragments along the file: its length comes from the `sidx` after the `moov`, else it's unknown (shown as –:––) until the file is downloaded.
- [x] Per selected folder, "Keep Downloaded" or on demand (D25), off for new folders: `source.keptFolders` (migration v8, which copies `folders`, so an update changes nothing), a toggle per folder in Sources. The planner reads the tags of new or changed files on demand (`onDemand`) and downloads, in kept folders, the paths known only by their tags; the runner reads tags before any download, one file at a time, through the scanner's import (`importTags`: a failed file is skipped until it changes, a lost connection stops the sync). A changed file on demand is read again, dropping a cached copy. A source's bytes count only what's on the device. Until playing on demand, a track not downloaded is skipped as if gone.
- [x] Play on demand: download, remux, play; the next two queued tracks download ahead while something plays. `SyncCenter.download` fetches a track outside the queue of jobs (a sync may take hours), through a foreground session: the background one waits for a server out of reach, and the music can't. The same track asked twice shares one download. The sweep leaves its files while an import runs or started since it read the rows (an exact guard, no time margin). The controller holds a track it's downloading as current with the engine paused (`fetching`), renames its queue in memory as tracks are promoted (by its downloads, or a sync's, at `reconcile`), and at the end of a track whose next one isn't here downloads it. Play buttons and the playing mark show a spinner meanwhile; a failure leaves the track paused and a banner says why.
- [x] Offline or away from Wi-Fi with Download on Wi-Fi Only: tracks not cached are dimmed and skipped. `SyncCenter.downloadBlocked` says why a track can't download now: no connection, Wi-Fi only on cellular, or its server out of reach (a download or sync that couldn't reach it marks it until the network changes or a sync reaches it). The controller skips those tracks going on (`after`), going back, and when a playlist starts on one; one asked for by itself (a tap, Up Next) shows a banner with the reason, and so does a playlist with nothing in reach. Lists, Up Next and CarPlay's Up Next dim them from the set of tracks not on the device, loaded with the library. Queues and custom playlists still hold every track, so a cycle stays a full permutation (D10) and they come back as soon as they're in reach.
- [x] The cache (D25): "Cache Size" in Settings › Sync (a menu picker: 1, 5, 10, 25 or 50 GB, 10 by default) with what it holds. The cache is the stored blobs with no path in Documents or in a folder kept downloaded (D8 reference counting: one kept path keeps the file). It's trimmed after each download to play, each sync, a source's removal and a smaller size: tracks never listened to go first, the oldest download first (the file's date), then the least recently listened (`trackPlay.lastPlayedAt`); never the track playing or the next two. Whatever its size, it leaves 2 GB free on the device. Evicting sets `blob.stored` off and the sweep deletes the file; the row, tags and plays stay. This replaces the "free space by evicting playlists" idea. "Clear Cache" (red, confirmed) evicts all of it but the track playing and the next two. A notice that Download on Wi-Fi Only kept a track from playing opens Settings › Sync. Views compare their tracks to the queue through the player's renames (`renamed`), so a track just downloaded keeps its place and its playing mark until they reload.
- **Verify:** on an iPhone over Wi-Fi, a folder on demand appears in the library with its covers before anything downloads; an album plays from the first tap, gapless, with exact seeks; filling the cache evicts the tracks listened to least recently, never the one playing or the next two; away from Wi-Fi, tracks not cached are dimmed and skipped.

### Phase 11: Formats, embedded lyrics and Spanish (D26, D27, D28)
Simplest first, one commit per step. If the MP3 spike goes badly, MP3 moves to a phase of its own and the rest ships.
- [ ] The format contract (D26) with FLAC and M4A only, no change in behavior: the existing tests are the net.
- [ ] Embedded lyrics (D27): the LRC reader in SalemCore (pure, tested), the view from Now Playing's bottom bar.
- [ ] WAV and AIFF: the ID3 reader, the RIFF and IFF chunk walk (whole file and by ranges), their fixtures.
- [ ] MP3: the spike (seeks with the seek tap, gapless with split tones, CBR and VBR, with and without a LAME header), then the format.
- [ ] Spanish (D28), last so it collects this phase's strings: every screen, CarPlay and the Info.plist strings. Plurals ("1 track", "2 tracks") through the catalog's variations; strings built in code (`String(format:)`, interpolations, `Text(verbatim:)`) checked one by one. The UI copy guidelines (AGENTS.md) hold in both languages, and a longer Spanish label must not crowd its control (Settings › Visualizer already puts slider labels above). `make strings-export` and `make strings-import`; "Adding a language" in the README.
- **Verify:** a WAV, an AIFF and an MP3 (CBR and VBR) import from Documents and on demand from WebDAV, with tags, cover, ReplayGain and an exact seek; an MP3 album plays gapless if the spike allows it; lyrics in a FLAC, an M4A and an MP3 show, synced when timed; the app in Spanish on the simulator (`make run ARGS="-AppleLanguages '(es)'"`: the inner quotes keep the parentheses from the recipe's shell), no label clipped.

### Phase 12: Subsonic and OpenSubsonic (D29)
- [ ] Spike against Navidrome in Docker: its folders against the files' paths, and what the planner's diff (D8) can compare per file (size, a date).
- [ ] `SalemSourceSubsonic` (list, download, auth), and adding a server in Sources as WebDAV or Subsonic.
- [ ] Tracks on demand with tags and covers from the API.
- [ ] rclone's `union` remote in `docs/webdav-server.md`.
- **Verify:** on the iPhone against Navidrome on the homelab: folders kept downloaded and on demand, gapless and exact seeks, play counts, offline.

### Phase 13: iPad and adaptive layout (D30)
- [ ] `TARGETED_DEVICE_FAMILY` 1,2; `TabView` with `.sidebarAdaptable`; grids that take as many columns as fit; Now Playing in two columns where there's width (cover or visualizer beside the controls; lyrics as a side panel).
- [ ] Every orientation and window size on the iPad; the iPhone stays portrait.
- [ ] Keyboard shortcuts (space to play or pause, ⌘← and ⌘→ to skip) and pointer hover, shared with the Mac.
- [ ] `make device` reaches an iPad as well as an iPhone.
- **Verify:** on the maintainer's iPad: windows from the smallest to full screen, rotation, the 20,000-track synthetic library scrolling smoothly, a hardware keyboard.

### Phase 14: Mac (D30)
- [ ] Spike: bit-perfect output (D30) on this Mac with a USB DAC.
- [ ] The macOS destination in `project.yml`; `#if os(iOS)` around the app delegate, CarPlay and the audio session; the sandbox's entitlements (outgoing connections, Keychain); `make mac` and `make run-mac`; CI builds it.
- [ ] Mac conventions: commands in the menu bar (Playback, View), Settings in its own window (`Settings` scene), media keys and Control Center through `MPRemoteCommandCenter` as today.
- **Verify:** on the maintainer's Mac: a WebDAV source syncs, a track on demand plays, an album is gapless, the media keys work, the visualizer draws, the DAC follows each track's rate.

### Phase 15: Apple Watch (D30)
- [ ] First, check that watchOS's Now Playing already controls Salem (play/pause, skip, volume).
- [ ] A watchOS target; WatchConnectivity: the iPhone sends what plays and the Playlists shelf (names, small covers), the watch sends commands. Check that a message from the watch wakes the iPhone app in the background.
- [ ] Now Playing with shuffle and repeat (active in the accent color, as on the iPhone), and the shelf to start a playlist.
- **Verify:** with a paired Apple Watch, or the watch simulator paired to the iPhone's: start a playlist from the wrist with the iPhone locked, skip, toggle shuffle and repeat, and see the iPhone, the lock screen and CarPlay follow.

### Phase 16: Release (last; waiting for the app icon)
- The app icon, from an artist: an Icon Composer `.icon` file, built from separate layers (a background and one to three foreground layers, SVG or 1024 px PNG) so the Liquid Glass, dark, clear and tinted variants work.
- One App Store record for iPhone, iPad, Mac and Apple Watch: the same bundle ID on every platform (universal purchase).
- Privacy manifest (`PrivacyInfo.xcprivacy`) listing the required-reason APIs in use when the phase starts (so far: `UserDefaults`, file dates in the scanner and the downloads, free disk space before a sync; GRDB ships its own), `THIRD_PARTY_NOTICES.md` (the in-app acknowledgements are Phase 10's About), optional CI on GitHub Actions.
- `make archive` and `make upload`, with `Config/ExportOptions.plist` (`app-store-connect`, automatic signing, build number managed by App Store Connect). The export runs with a system-only `PATH`: Homebrew's rsync breaks it with "Copy failed".
- `MARKETING_VERSION` 1.0.0, the same string as the App Store Connect version (a new record starts at "1.0").
- `docs/app-store.md` with the listing and the App Review notes; `docs/privacy.md` (Phase 10) checked again against the code, and its URL given to App Store Connect.
- App Review needs music to test with: a demo WebDAV server with public-domain recordings, or notes on copying files in through Files or Finder. Proposal first; it also shapes the Content Rights answer and guideline 5.2.3 (apps that download media).
- Screenshots from a Release build, with public-domain recordings and generated covers, the status bar at 9:41, one set per language: the `iPhone 18 Pro` simulator (1206 × 2622, the size App Store Connect asks for), a 13-inch iPad, the Mac, the Apple Watch.
- TestFlight, then submission.

### Optional, after the MVP (unscheduled)
Ideas worth keeping, not commitments. Each one starts with a proposal (options, tradeoffs) before any code. Lightness is the constraint behind all of them: Salem must stay usable on the smallest iOS 27 iPhones (iPhone 11, iPhone SE 2nd gen, 64 GB).

- **Import and remove originals ("inbox" mode).** Files copied into Documents are imported, verified and then deleted, so a local FLAC isn't stored twice; tracks stay in the library until removed in the app. Needs a way to delete tracks in the app and a setting to choose between mirror and inbox. Synced files already keep only the stored copy (D8).
- **Rules at a glance.** A playlist's rules (shuffle, repeat, resume, subfolders) shown where the playlist is, so they're seen without opening Rules. Proposal first: where they go (the playlist's header, Now Playing), how they read in a glance, and whether a tap opens Rules.
- **Search: Show All.** Search lists at most 10 of each kind (artists, albums, playlists, folders, songs); a "Show All" per section would open the full list of that kind.
- **Duplicate as Playlist.** A folder on the Playlists shelf can't take tracks: its songs are the server's, and Salem never writes there. "Duplicate as Playlist" would copy its tracks, in its order, into a new custom playlist that can be edited; the folder stays as it is.
- **Clear listening history.** In Settings, as a browser does: the last hour, today, or all time. It deletes the dated plays (`play`, migration v6); all time also zeroes the counts (`trackPlay`), so "Ever" matches. It's for privacy, not space: a play takes ~170 bytes, ~6 MB a year at 100 plays a day.
- **Sort names.** Read the sort tags (`ALBUMARTISTSORT`, `ARTISTSORT`, `ALBUMSORT`; M4A `soaa`, `soar`, `soal`) and sort and index by them when present, so "The Beatles" goes under B. Without them, a rule that ignores a leading "The" is the fallback to consider. Non-Latin names could be indexed by a transliteration instead of one shared group.

#### More sync sources (formerly Phase 11)
After the release; Subsonic is Phase 12 (D29). Options to read before deciding. Every backend stays MIT-compatible: no SDKs, plain `URLSession` and system frameworks.

1. **A Files folder (recommended first).** The user picks a folder in the system picker (`UIDocumentPickerViewController`) and Salem keeps a security-scoped bookmark to it. That one backend reaches whatever Files reaches: iCloud Drive, the File Provider extensions of Dropbox, Google Drive, OneDrive and Synology, USB drives, and **SMB through iOS's own client** (Files › Connect to Server). No dependency, no OAuth, no API keys, and it replaces the AMSMB2 plan (D7) and its LGPL. Limits: files are copied only while Salem runs (or in a `BGProcessingTask` the system grants), and how well it works depends on each provider's extension (reading a file through `NSFileCoordinator` downloads it whole). Spike: a Synology or Samba share through Connect to Server, and iCloud Drive with files not downloaded.
2. **Backends of our own**, where background downloads and the on-play cache (D25) matter:

| Backend | How | Cost or friction |
|---|---|---|
| S3-compatible (MinIO, Garage, Backblaze B2, Cloudflare R2) | HTTPS, SigV4 signing with CryptoKit; presigned URLs download in the background | None; fits a homelab |
| Dropbox | REST with OAuth PKCE (`ASWebAuthenticationSession`); a 4-hour temporary link downloads in the background | Dropbox's free production review |
| OneDrive | Microsoft Graph; `/content` redirects to a pre-authenticated URL | Free app registration |
| Google Drive | REST v3 | **Recurring cost:** reading the whole Drive (`drive.readonly`) is a restricted scope and needs a yearly security assessment (CASA) by a paid lab. Through the Files folder it costs nothing |
| SMB directly | SMBClient (pure Swift, MIT) | Only if Connect to Server falls short |

3. **Money (to decide).** MIT allows selling the app; the name "Salem" is protected as a trademark, not by the license, and building from source stays free. Option: WebDAV, the Files folder and SMB free; a one-time "Salem Pro" in-app purchase for the cloud backends of our own (background downloads and the cache). One-time rather than a subscription: there's no server of ours to pay for.

---

## 4. Resolved questions

1. **Folder playlists include subfolders by default**, so a playlist can cover a whole artist (`Artist → Albums → Tracks`).
2. **Custom playlists come after the MVP** (Phase 5).
3. **Duplicate files across synced folders are stored once** (D8, content-addressed by SHA-256).
