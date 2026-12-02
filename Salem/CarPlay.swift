import CarPlay
import ImageIO
import Observation
import SalemCore
import SalemLibrary

/// The CarPlay scene (plan D11): Playlists, Recent and Albums tabs whose items play as their rules say, then Now
/// Playing with shuffle, repeat and Up Next. The library and the player live in `AppDelegate`, created at launch even when iOS starts Salem
/// for CarPlay alone. The lists follow the library and playback while the car is connected.
final class CarPlayScene: UIResponder, CPTemplateApplicationSceneDelegate,
    @preconcurrency CPNowPlayingTemplateObserver  // CarPlay calls it on the main thread; checked at run time
{
    private var interface: CPInterfaceController?
    private let playlists = CPListTemplate(title: "Playlists", sections: [])
    private let recent = CPListTemplate(title: "Recent", sections: [])
    private let albums = CPListTemplate(title: "Albums", sections: [])
    /// Every item shown, with what it plays: the playing mark follows playback on them.
    private var items: [(source: PlaylistSource, item: CPListItem)] = []
    /// Covers already sized for the car's screen, by artwork ID, so a reload doesn't decode them again.
    private var covers: [String: UIImage] = [:]
    private var observers: [Task<Void, Never>] = []
    /// The Up Next list while it's open (CarPlay holds it): it follows the queue.
    private weak var upNext: CPListTemplate?

    func templateApplicationScene(
        _ scene: CPTemplateApplicationScene, didConnect interfaceController: CPInterfaceController
    ) {
        interface = interfaceController
        playlists.tabImage = UIImage(systemName: "music.note.list")
        playlists.emptyViewTitleVariants = ["No playlists yet"]
        playlists.emptyViewSubtitleVariants = ["Create one on your iPhone."]
        recent.tabImage = UIImage(systemName: "clock")
        recent.emptyViewTitleVariants = ["Nothing played yet"]
        albums.tabImage = UIImage(systemName: "square.stack")
        albums.emptyViewTitleVariants = ["No albums yet"]
        albums.emptyViewSubtitleVariants = ["Add music on your iPhone."]
        interfaceController.setRootTemplate(
            CPTabBarTemplate(templates: [playlists, recent, albums]), animated: false, completion: nil)
        guard let app = AppDelegate.shared else { return }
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
        // `Observations` emits now and after each change to what its closure reads, like a MobX reaction.
        observers = [
            Task { [weak self] in
                let library = Observations {
                    (
                        app.libraryRevision, app.listed, app.customPlaylists.map(\.source), app.hiddenFromAlbums,
                        app.player?.playlist?.source
                    )
                }
                for await _ in library { await self?.reload() }
            },
            Task { [weak self] in
                for await _ in Observations({ (app.player?.playlist?.source, app.player?.isPlaying) }) {
                    self?.showPlaying()
                }
            },
            Task { [weak self] in
                for await _ in Observations({ app.player?.queue }) { await self?.showUpNext() }
            },
        ]
    }

    func templateApplicationScene(
        _ scene: CPTemplateApplicationScene, didDisconnectInterfaceController interfaceController: CPInterfaceController
    ) {
        for observer in observers { observer.cancel() }
        CPNowPlayingTemplate.shared.remove(self)
        (interface, observers, items, covers) = (nil, [], [], [:])
    }

    /// Up Next (plan D21) from Now Playing: what plays after the current track in this cycle. A tap plays it now and goes
    /// back to Now Playing; reordering and removing stay on the iPhone.
    func nowPlayingTemplateUpNextButtonTapped(_ nowPlayingTemplate: CPNowPlayingTemplate) {
        let list = CPListTemplate(title: "Up Next", sections: [])
        list.emptyViewTitleVariants = ["Nothing up next"]
        upNext = list
        interface?.pushTemplate(list, animated: true, completion: nil)
        Task { await showUpNext() }
    }

    /// The open Up Next list, from the queue as it is now; as many tracks as CarPlay shows.
    private func showUpNext() async {
        guard upNext != nil, let app = AppDelegate.shared, let database = app.scanner?.database else { return }
        let ids = Array((app.player?.queue?.upNext ?? []).prefix(CPListTemplate.maximumItemCount))
        let tracks = (try? await database.tracks(ids)) ?? [:]
        let rows = ids.compactMap { id in
            tracks[id].map { track in
                let row = CPListItem(text: track.title ?? "Untitled", detailText: track.artist)
                if let artworkID = track.artworkID { setCover(artworkID, on: row) }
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

    /// The three lists from the library as it is now.
    private func reload() async {
        guard let database = AppDelegate.shared?.scanner?.database else { return }
        let listed = (try? await database.listedPlaylists()) ?? []
        let played = (try? await database.recentlyPlayed(limit: CPListTemplate.maximumItemCount)) ?? []
        let all = (try? await database.albums()) ?? []
        items = []
        playlists.updateSections([CPListSection(items: listed.map(item))])
        recent.updateSections([CPListSection(items: played.map(item))])
        albums.updateSections(albumSections(all))
        showPlaying()
    }

    /// Albums by artist, A–Z, in sections with an index, as on the iPhone. When they don't fit in one list, the letters
    /// come first, each opening its albums.
    private func albumSections(_ all: [Album]) -> [CPListSection] {
        let groups = IndexSection.grouped(all) { $0.artist ?? "" }
        if all.count <= CPListTemplate.maximumItemCount, groups.count <= CPListTemplate.maximumSectionCount {
            return groups.map { group in
                CPListSection(
                    items: group.items.map { item(PlaylistSummary($0)) }, header: Self.title(of: group.section),
                    sectionIndexTitle: Self.indexTitle(of: group.section))
            }
        }
        let letters = groups.map { group in
            let title = Self.title(of: group.section)
            let row = CPListItem(
                text: title, detailText: group.items.count == 1 ? "1 album" : "\(group.items.count) albums")
            row.accessoryType = .disclosureIndicator
            row.handler = { [weak self] _, completion in
                self?.showAlbums(group.items, titled: title)
                completion()
            }
            return row
        }
        return [CPListSection(items: letters)]
    }

    // ponytail: a letter with more albums than `maximumItemCount` shows only its first ones (CarPlay trims the rest),
    // and an open letter's list isn't rebuilt when the library changes. Splitting by the second letter, and keeping a
    // reference to the open list, would cover both.
    private func showAlbums(_ letterAlbums: [Album], titled title: String) {
        let list = CPListTemplate(
            title: title, sections: [CPListSection(items: letterAlbums.map { item(PlaylistSummary($0)) })])
        showPlaying()
        interface?.pushTemplate(list, animated: true, completion: nil)
    }

    /// A row that plays `summary`'s playlist, with its first cover (a custom playlist's 2×2 cover is the iPhone's).
    private func item(_ summary: PlaylistSummary) -> CPListItem {
        let detail: String? =
            switch summary.source {
            case .custom: "Playlist"
            case .folder: summary.subtitle ?? "Folder"
            case .album: summary.subtitle
            }
        let item = CPListItem(text: summary.title, detailText: detail)
        item.playingIndicatorLocation = .trailing
        item.handler = { [weak self] _, completion in
            Task {
                await self?.play(summary.source)
                completion()
            }
        }
        if let artworkID = summary.artworkID { setCover(artworkID, on: item) }
        items.append((summary.source, item))
        return item
    }

    /// The playing mark on what plays, while it plays.
    private func showPlaying() {
        let player = AppDelegate.shared?.player
        let playing = player?.isPlaying == true ? player?.playlist?.source : nil
        for (source, item) in items { item.isPlaying = source == playing }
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
        case .otherScript: "Other Scripts"
        }
    }

    private static func indexTitle(of section: IndexSection) -> String {
        section == .otherScript ? "•" : title(of: section)
    }

    /// Plays `source` where its `onReturn` rule says, and shows Now Playing once it plays.
    private func play(_ source: PlaylistSource) async {
        guard let app = AppDelegate.shared else { return }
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
        await app.play(source)
        guard let interface, app.player?.playlist?.source == source,
            interface.topTemplate !== CPNowPlayingTemplate.shared
        else { return }
        _ = try? await interface.pushTemplate(CPNowPlayingTemplate.shared, animated: true)
    }
}
