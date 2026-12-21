import CarPlay
import ImageIO
import Observation
import SalemCore
import SalemLibrary

/// The CarPlay scene (plan D11): Playlists, Recent and Albums tabs whose items play as their rules say, then Now
/// Playing with shuffle, repeat and Up Next. The library and the player live in `AppDelegate`, created at launch even
/// when iOS starts Salem for CarPlay alone. The lists follow the library and playback while the car is connected.
final class CarPlayScene: UIResponder, CPTemplateApplicationSceneDelegate,
    @preconcurrency CPNowPlayingTemplateObserver  // CarPlay calls it on the main thread; checked at run time
{
    private var interface: CPInterfaceController?
    private let playlists = CPListTemplate(title: String(localized: "Playlists"), sections: [])
    private let recent = CPListTemplate(title: String(localized: "Recent"), sections: [])
    private let albums = CPListTemplate(title: String(localized: "Albums"), sections: [])
    /// The rows of each list, with what they play: the playing mark follows playback on them. A letter's list (Albums,
    /// letters first) keeps its rows while it's the one open.
    private var rows: [ObjectIdentifier: [(source: PlaylistSource, item: CPListItem)]] = [:]
    private var openLetter: ObjectIdentifier?
    // ponytail: kept for the whole connection, so browsing every letter of a large library holds every cover (tens of
    // KB each at the car's size). An `NSCache` would let the system drop them under memory pressure.
    /// Covers already sized for the car's screen, by artwork ID, so a reload doesn't decode them again.
    private var covers: [String: UIImage] = [:]
    private var observers: [Task<Void, Never>] = []
    /// The Up Next list while it's open (CarPlay holds it): it follows the queue.
    private weak var upNext: CPListTemplate?

    /// Downloaded Only, as the iPhone has it (plan D35).
    private var downloadedOnly: Bool { AppDelegate.shared?.downloadedOnly ?? false }

    func templateApplicationScene(
        _ scene: CPTemplateApplicationScene, didConnect interfaceController: CPInterfaceController
    ) {
        interface = interfaceController
        playlists.tabImage = UIImage(systemName: "music.note.list")
        playlists.emptyViewTitleVariants = [String(localized: "No playlists yet")]
        playlists.emptyViewSubtitleVariants = [String(localized: "Create one on your iPhone.")]
        recent.tabImage = UIImage(systemName: "clock")
        recent.emptyViewTitleVariants = [String(localized: "Nothing played yet")]
        albums.tabImage = UIImage(systemName: "square.stack")
        albums.emptyViewTitleVariants = [String(localized: "No albums yet")]
        albums.emptyViewSubtitleVariants = [String(localized: "Add music on your iPhone.")]
        interfaceController.setRootTemplate(
            CPTabBarTemplate(templates: [playlists, recent, albums]), animated: false, completion: nil)
        guard let app = AppDelegate.shared else { return }
        // A launch from the car alone never brings the app to the foreground, where it syncs: it does here, and the
        // player takes what another device played later, through whatever the iPhone reaches on the road (plan D31).
        app.devices.sync()
        // Shuffle and repeat show as selected from what `SystemControls` publishes; a tap is the action.
        let nowPlaying = CPNowPlayingTemplate.shared
        nowPlaying.isUpNextButtonEnabled = true
        nowPlaying.add(self)
        nowPlaying.updateNowPlayingButtons([
            CPNowPlayingShuffleButton { _ in
                if let player = app.player { player.setShuffle(!player.rules.shuffle) }
            },
            CPNowPlayingRepeatButton { _ in
                if let player = app.player { player.setRepeat(player.rules.repeatMode.cycled) }
            },
        ])
        // Each list reloads only on what it shows: Albums reads the whole library, so not on every play.
        observers = [
            // The playlist playing: Most Played shows up after the first play, and shows the period playing.
            follow(
                { (app.libraryRevision, app.listed, app.customPlaylists.map(\.source), app.player?.playlist?.source) },
                then: { await $0.showPlaylists() }),
            follow({ (app.libraryRevision, app.player?.playlist?.source) }, then: { await $0.showRecent() }),
            follow({ (app.libraryRevision, app.hiddenFromAlbums) }, then: { await $0.showAlbums() }),
            follow({ (app.player?.playlist?.source, app.player?.isPlaying) }, then: { $0.showPlaying() }),
            follow({ app.player?.queue }, then: { await $0.showUpNext() }),
        ]
    }

    func templateApplicationScene(
        _ scene: CPTemplateApplicationScene, didDisconnectInterfaceController interfaceController: CPInterfaceController
    ) {
        for observer in observers { observer.cancel() }
        CPNowPlayingTemplate.shared.remove(self)
        AppDelegate.shared?.devices.sync(sendOnly: true)  // where the car left it
        (interface, observers, rows, openLetter, covers) = (nil, [], [:], nil, [:])
    }

    /// Runs `action` now and after every change to what `value` reads, until the car disconnects. `Observations` is the
    /// async sequence of those changes, like a MobX reaction.
    private func follow<Value: Sendable>(
        _ value: @escaping @MainActor @Sendable () -> Value,
        then action: @escaping @MainActor (CarPlayScene) async -> Void
    ) -> Task<Void, Never> {
        Task { [weak self] in
            for await _ in Observations(value) {
                guard let self else { return }
                await action(self)
            }
        }
    }

    /// Up Next (plan D21) from Now Playing: what plays after the current track in this cycle. A tap plays it now and goes
    /// back to Now Playing; reordering and removing stay on the iPhone.
    func nowPlayingTemplateUpNextButtonTapped(_ nowPlayingTemplate: CPNowPlayingTemplate) {
        let list = CPListTemplate(title: String(localized: "Up Next"), sections: [])
        list.emptyViewTitleVariants = [String(localized: "Nothing up next")]
        upNext = list
        interface?.pushTemplate(list, animated: true, completion: nil)
        Task { await showUpNext() }
    }

    /// The open Up Next list, from the queue as it is now; as many tracks as CarPlay shows.
    private func showUpNext() async {
        guard upNext != nil, let app = AppDelegate.shared, let player = app.player else { return }
        let ids = Array((player.queue?.upNext ?? []).prefix(CPListTemplate.maximumItemCount))
        let tracks = await app.read("CarPlay Up Next") { try await $0.tracks(ids) } ?? [:]
        // The queue changed while its tracks were read: the newer call shows it.
        guard ids == Array((player.queue?.upNext ?? []).prefix(CPListTemplate.maximumItemCount)) else { return }
        let rows = ids.compactMap { id in
            tracks[id].map { track in
                let row = CPListItem(text: track.title ?? String(localized: "Untitled"), detailText: track.artist)
                if let artworkID = track.artworkID { setCover(artworkID, on: row) }
                row.isEnabled = AppDelegate.shared?.canPlay(id) ?? true  // out of reach (plan D25): skipped
                row.handler = { [weak self] _, completion in
                    AppDelegate.shared?.player?.jump(to: id)
                    self?.interface?.popTemplate(animated: true, completion: nil)
                    completion()
                }
                return row
            }
        }
        upNext?.updateSections([CPListSection(items: rows)])
    }

    /// The Playlists shelf (plan D20), as the iPhone shows it.
    private func showPlaylists() async {
        guard let app = AppDelegate.shared else { return }
        let period = app.shelfPeriod()
        let mostPlayed = await app.read("CarPlay Most Played") { try await $0.summary(of: .mostPlayed(period: period)) }
        let listed =
            await app.read("CarPlay playlists") { try await $0.listedPlaylists(downloadedOnly: downloadedOnly) } ?? []
        fill(playlists, [((mostPlayed.map { [$0] } ?? []) + listed, nil, nil)])
    }

    /// What was played last, albums and folders off the shelf included.
    private func showRecent() async {
        guard let app = AppDelegate.shared else { return }
        let played =
            await app.read("CarPlay recent") {
                try await $0.recentlyPlayed(limit: CPListTemplate.maximumItemCount, downloadedOnly: downloadedOnly)
            } ?? []
        fill(recent, [(played, nil, nil)])
    }

    /// Albums by artist, A–Z, in sections with an index, as on the iPhone. When they don't fit in one list, the letters
    /// come first, each opening its albums.
    private func showAlbums() async {
        guard let app = AppDelegate.shared else { return }
        let all = await app.read("CarPlay albums") { try await $0.albums(downloadedOnly: downloadedOnly) } ?? []
        let groups = IndexSection.grouped(all) { $0.artist ?? "" }
        if all.count <= CPListTemplate.maximumItemCount, groups.count <= CPListTemplate.maximumSectionCount {
            return fill(
                albums,
                groups.map { group in
                    (
                        group.items.map { PlaylistSummary($0) }, Self.title(of: group.section),
                        Self.indexTitle(of: group.section)
                    )
                })
        }
        let letters = groups.map { group in
            let title = Self.title(of: group.section)
            let row = CPListItem(
                text: title, detailText: String(localized: "\(group.items.count) albums"))
            row.accessoryType = .disclosureIndicator
            row.handler = { [weak self] _, completion in
                self?.showLetter(group.items, titled: title)
                completion()
            }
            return row
        }
        rows[ObjectIdentifier(albums)] = nil
        albums.updateSections([CPListSection(items: letters)])
    }

    // ponytail: a letter with more albums than `maximumItemCount` shows only its first ones (CarPlay trims the rest),
    // and an open letter's list isn't rebuilt when the library changes. Splitting by the second letter, and rebuilding
    // the open list in `showAlbums`, would cover both.
    private func showLetter(_ letterAlbums: [Album], titled title: String) {
        let list = CPListTemplate(title: title, sections: [])
        if let openLetter { rows[openLetter] = nil }
        openLetter = ObjectIdentifier(list)
        fill(list, [(letterAlbums.map { PlaylistSummary($0) }, nil, nil)])
        interface?.pushTemplate(list, animated: true, completion: nil)
    }

    /// Fills `list` with rows that play `summaries`, in sections with an optional header and index title, and keeps the
    /// rows for the playing mark.
    private func fill(
        _ list: CPListTemplate, _ sections: [(summaries: [PlaylistSummary], header: String?, index: String?)]
    ) {
        var shown: [(source: PlaylistSource, item: CPListItem)] = []
        list.updateSections(
            sections.map { section in
                let items = section.summaries.map { summary in
                    let row = item(summary)
                    shown.append((summary.source, row))
                    return row
                }
                return CPListSection(items: items, header: section.header, sectionIndexTitle: section.index)
            })
        rows[ObjectIdentifier(list)] = shown
        showPlaying()
    }

    /// A row that plays `summary`'s playlist, with its first cover (a custom playlist's 2×2 cover is the iPhone's).
    private func item(_ summary: PlaylistSummary) -> CPListItem {
        let detail: String? =
            switch summary.source {
            case .custom: String(localized: "Playlist")
            case .folder: summary.detail ?? String(localized: "Folder")
            case .album: summary.detail
            case .mostPlayed: summary.detail
            }
        let item = CPListItem(text: summary.name, detailText: detail)
        item.playingIndicatorLocation = .trailing
        item.handler = { [weak self] _, completion in
            Task {
                await self?.play(summary.source)
                completion()
            }
        }
        if let artworkID = summary.artworkID { setCover(artworkID, on: item) }
        return item
    }

    /// The playing mark on what plays, while it plays.
    private func showPlaying() {
        let player = AppDelegate.shared?.player
        let playing = player?.isPlaying == true ? player?.playlist?.source : nil
        for (source, item) in rows.values.joined() { item.isPlaying = source == playing }
    }

    /// Sets the cover on `item` once it's decoded, at the size CarPlay shows it (plan D16's 600 px thumbnail, smaller).
    private func setCover(_ artworkID: String, on item: CPListItem) {
        if let cover = covers[artworkID] { return item.setImage(cover) }
        guard let url = AppDelegate.shared?.coverURL(artworkID, thumbnail: true) else { return }
        let scale = interface?.carTraitCollection.displayScale ?? 2
        let size = CPListItem.maximumImageSize
        Task {
            guard let cover = await Self.downsample(url, toPixels: max(size.width, size.height) * scale, scale: scale)
            else { return }
            covers[artworkID] = cover
            item.setImage(cover)
        }
    }

    /// Decodes a cover straight to `pixels` on its longer side, off the main actor (`@concurrent`: on the shared pool of
    /// threads, like a task on a Java executor), so the full thumbnail is never held in memory.
    @concurrent
    private nonisolated static func downsample(_ url: URL, toPixels pixels: CGFloat, scale: CGFloat) async -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: pixels,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: image, scale: scale, orientation: .up)
    }

    private static func title(of section: IndexSection) -> String {
        switch section {
        case .number: "#"
        case .letter(let letter): String(letter)
        case .otherScript: String(localized: "Other Scripts")
        }
    }

    private static func indexTitle(of section: IndexSection) -> String {
        section == .otherScript ? "•" : title(of: section)
    }

    /// Plays `source` where its `onReturn` rule says, and shows Now Playing once it plays.
    private func play(_ source: PlaylistSource) async {
        guard let app = AppDelegate.shared else { return }
        await app.play(source)
        guard let interface, app.player?.playlist?.source == source,
            interface.topTemplate !== CPNowPlayingTemplate.shared
        else { return }
        _ = try? await interface.pushTemplate(CPNowPlayingTemplate.shared, animated: true)
    }
}
