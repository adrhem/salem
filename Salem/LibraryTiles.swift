import SalemCore
import SalemLibrary
import SalemPlayback
import SwiftUI

/// Playlists as a list or a grid of covers, under a header pinned to the top while scrolling. Both are lazy: a row
/// or cell is built when it scrolls near the screen, and its cover is decoded then, off the main thread, and dropped
/// when it leaves (`Cover`), so scrolling costs the same with 20 albums or 2,000 (plan D16).
struct CoverCollection<Data: RandomAccessCollection, Tile: View, Header: View, Footer: View>: View
where Data.Element: Identifiable, Data.Element.ID: Sendable {
    let layout: Layout
    let data: Data
    /// The first item of each A–Z section, for a `LetterIndex` on the right; nil for none (sorted by plays, or few).
    var index: [IndexSection: Data.Element.ID]?
    /// Whether `data` runs Z to A, and so the index.
    var descending = false
    @ViewBuilder let tile: (Data.Element) -> Tile
    @ViewBuilder var header: () -> Header
    /// Below the playlists: loose tracks, or what to show when there's nothing.
    @ViewBuilder var footer: () -> Footer

    @AppStorage(.gridCoverWidth) private var coverWidth = GridZoom.standard
    @State private var position = ScrollPosition()
    /// The pinned header's height: a jump lands this far down, below it.
    @State private var headerHeight: CGFloat = 0
    /// Set by a jump to an item, until the scroll that follows moves it out from under the header.
    @State private var clearsHeader = false

    var body: some View {
        scrollView
            .scrollPosition($position)
            // A jump puts the item at the top, under the pinned header: once there, scroll back by the header's height.
            // `scrollTo(y:)` counts from the content's top; `contentOffset` from above the bars over it.
            .onScrollGeometryChange(for: CGFloat.self, of: { $0.contentOffset.y + $0.contentInsets.top }) {
                _, offset in
                guard clearsHeader else { return }
                clearsHeader = false
                position.scrollTo(y: offset - headerHeight)
            }
            // A jump that didn't scroll (its item was already as far as the list goes) leaves no change to wait for:
            // the user's next drag must not be the one moved.
            .onScrollPhaseChange { _, phase in
                if phase == .interacting { clearsHeader = false }
            }
            .overlay(alignment: .trailing) {
                if let index, LetterIndex.isAvailable {
                    GeometryReader { geometry in
                        LetterIndex(
                            sections: descending ? IndexSection.all.reversed() : IndexSection.all,
                            present: Set(index.keys), height: geometry.size.height
                        ) { section in
                            guard let id = index[section] else { return }
                            clearsHeader = true
                            position.scrollTo(id: id, anchor: .top)
                        }
                        .padding(.trailing, 2)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                    }
                    .padding(.top, headerHeight)  // below the pinned header, clear of its controls
                }
            }
    }

    private var scrollView: some View {
        ScrollView {
            LazyVStack(spacing: 16, pinnedViews: [.sectionHeaders]) {
                Section {
                    switch layout {
                    case .grid:
                        LazyVGrid(
                            columns: [
                                GridItem(.adaptive(minimum: CGFloat(coverWidth)), spacing: 16, alignment: .top)
                            ], spacing: 20
                        ) {
                            ForEach(data, content: tile)
                        }
                        .padding(.horizontal)
                        .padding(.trailing, index == nil ? 0 : 10)  // clear of the index
                    case .list:
                        if !data.isEmpty {
                            LazyVStack(spacing: 0) {
                                ForEach(data) { item in
                                    tile(item).padding(.horizontal).padding(.vertical, 8)
                                    if item.id != data.last?.id { Divider().padding(.leading, 76) }
                                }
                            }
                            .card()
                            .padding(.trailing, index == nil ? 0 : 10)
                        }
                    }
                    footer()
                } header: {
                    header()
                        .padding(.horizontal)
                        .padding(.vertical, 8)
                        .background(Color.groupedBackground)
                        .onGeometryChange(for: CGFloat.self, of: \.size.height) { headerHeight = $0 }
                }
            }
            .padding(.bottom)
        }
        .background(Color.groupedBackground)
    }
}

extension View {
    /// Rows grouped on a rounded card, as an inset grouped list draws them.
    func card() -> some View {
        background(Color.secondaryGroupedBackground, in: .rect(cornerRadius: 24))
            .padding(.horizontal)
    }
}

/// A playlist as a row or as a cell, opening its screen. The one playing has its name in the accent color.
struct PlaylistTile: View {
    let summary: PlaylistSummary
    let layout: Layout
    /// The cover's stand-in while there's none.
    var placeholder = "music.note"
    /// In a `List`, which draws the row's chevron and highlight itself; on a shelf's card, the tile draws them.
    var inList = false
    /// Where folders and custom playlists mix (the Playlists shelf, search): each one's kind under its title.
    var showsKind = false
    private var app: AppDelegate { .shared }
    @State private var renaming = false
    @State private var deleting = false

    var body: some View {
        let link = NavigationLink(value: summary.source) {
            switch layout {
            case .list: row
            case .grid: cell
            }
        }
        Group { if inList { link } else { link.buttonStyle(.plain).hoverHighlight() } }
            .contextMenu {
                Button("Play", systemImage: "play.fill") { Task { await app.play(summary.source) } }
                Button("Shuffle", systemImage: "shuffle") { Task { await app.shuffle(summary.source) } }
                AddToPlaylistMenu(addition: .playlist(summary.source), excluding: summary.source)
                KeepDownloadedToggle(source: summary.source)
                if case .custom = summary.source {
                    Divider()
                    Button("Rename…", systemImage: "pencil") { renaming = true }
                    Button("Delete Playlist…", systemImage: "trash", role: .destructive) { deleting = true }
                }
                if case .folder(let sourceID, let path) = summary.source {
                    let folder = Folder(sourceID: sourceID, path: path)
                    let hidden = app.isHiddenFromAlbums(folder)
                    Divider()
                    if app.listed.contains(summary.source) {
                        Button("Remove From Playlists", systemImage: "minus.circle") {
                            Task { await app.setListed(summary.source, false) }
                        }
                    } else {
                        Button("Add to Playlists", systemImage: "plus.circle") {
                            Task { await app.setListed(summary.source, true) }
                        }
                    }
                    Toggle(
                        "Hide From Albums", systemImage: "square.stack",
                        isOn: Binding {
                            hidden
                        } set: { on in
                            Task { await app.setHiddenFromAlbums(folder, on) }
                        }
                    )
                    // Hidden with the folder it's in: shown again from there.
                    .disabled(hidden && !app.hiddenFromAlbums.contains(folder))
                }
            }
            .customPlaylistActions(summary.source, name: summary.name, renaming: $renaming, deleting: $deleting)
            // VoiceOver focuses the link, not the play button inside it.
            .accessibilityAction(named: "Play") { Task { await app.play(summary.source) } }
            .accessibilityAction(named: "Shuffle") { Task { await app.shuffle(summary.source) } }
    }

    private var isPlaying: Bool { app.player?.playlist?.source == summary.source }

    private var row: some View {
        HStack(spacing: 12) {
            PlaylistCover(
                source: summary.source, title: summary.name, artworkIDs: summary.artworkIDs, size: 48,
                placeholder: placeholder
            )
            .frame(width: 48, height: 48)
            .clipShape(.rect(cornerRadius: 6))
            VStack(alignment: .leading) {
                HStack(spacing: 4) {
                    Text(summary.name).foregroundStyle(isPlaying ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                    KeptMark(source: summary.source)
                }
                if showsKind || summary.detail != nil {
                    subtitle.font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            Spacer()
            PlayOrPlaying(isCurrent: isPlaying, title: summary.name) { await app.play(summary.source) }
            if !inList { Image(systemName: "chevron.right").font(.footnote.bold()).foregroundStyle(.tertiary) }
        }
        .contentShape(.rect)
    }

    private var cell: some View {
        VStack(alignment: .leading, spacing: 2) {
            PlaylistCover(
                source: summary.source, title: summary.name, artworkIDs: summary.artworkIDs, size: 200,
                placeholder: placeholder
            )
            .clipShape(.rect(cornerRadius: 10))
            .overlay(alignment: .bottomTrailing) {
                PlayOrPlaying(isCurrent: isPlaying, title: summary.name) { await app.play(summary.source) }
                    .background(.regularMaterial, in: .circle)
                    .padding(4)
            }
            .padding(.bottom, 6)
            HStack(spacing: 4) {
                Text(summary.name).font(.subheadline.weight(.semibold))
                    .foregroundStyle(isPlaying ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                KeptMark(source: summary.source).font(.subheadline)
            }
            subtitle.font(.footnote).foregroundStyle(.secondary)
        }
        .lineLimit(1)
        .contentShape(.rect)
    }

    /// The line under the title; with `showsKind`, "Playlist" or a folder's symbol and the folder it's in.
    @ViewBuilder private var subtitle: some View {
        switch (showsKind, summary.source) {
        case (true, .custom): Label("Playlist", systemImage: "music.note.list")
        case (true, .folder): Label(summary.detail ?? String(localized: "Folder"), systemImage: "folder")
        case (true, .mostPlayed): Label(summary.detail ?? "", systemImage: "chart.bar")
        default: Text(summary.detail ?? " ")
        }
    }
}

/// A playlist's cover (plan D16, Phase 5): four different album covers in a 2×2 grid when it has them, else its first
/// one. A custom playlist with none shows its name on the accent color. Built from the thumbnails when shown, so
/// nothing is stored.
struct PlaylistCover: View {
    let source: PlaylistSource
    let title: String
    let artworkIDs: [String]
    /// The side it's shown at, in points, for a thumbnail decoded at that size; nil for the full-size cover (a
    /// playlist's screen).
    let size: CGFloat?
    var placeholder = "music.note"
    private var app: AppDelegate { .shared }
    @AppStorage(.accentColor) private var accent = Accent.red

    var body: some View {
        if artworkIDs.count >= 4 {
            Grid(horizontalSpacing: 0, verticalSpacing: 0) {
                GridRow {
                    quarter(0)
                    quarter(1)
                }
                GridRow {
                    quarter(2)
                    quarter(3)
                }
            }
            .accessibilityHidden(true)
        } else if artworkIDs.isEmpty, source.asFolder == nil, !source.isAlbum {
            LinearGradient(
                colors: [accent.color, accent.color.opacity(0.6)], startPoint: .topLeading, endPoint: .bottomTrailing
            )
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                Text(title)
                    .font(.system(size: (size ?? 240) / 6, weight: .bold))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                    .minimumScaleFactor(0.5)
                    .padding((size ?? 240) / 12)
            }
            .accessibilityHidden(true)  // the name is next to it
        } else {
            Cover(
                url: app.coverURL(artworkIDs.first, thumbnail: size != nil), thumbnail: size, placeholder: placeholder)
        }
    }

    /// A quarter of the grid: a thumbnail is enough even on a playlist's screen (600 px for ~120 pt).
    private func quarter(_ index: Int) -> some View {
        Cover(url: app.coverURL(artworkIDs[index], thumbnail: true), thumbnail: (size ?? 240) / 2)
    }
}

/// On a tile: the playing mark while it plays, which pauses it; a play button otherwise, so a playlist starts (or
/// resumes, per its rules, or after a pause) without opening it. A button inside the tile's link: the innermost
/// control takes the tap.
struct PlayOrPlaying: View {
    /// The playlist loaded in the player, playing or paused.
    let isCurrent: Bool
    let title: String
    let play: () async -> Void
    private var app: AppDelegate { .shared }

    var body: some View {
        Group {
            if isCurrent, app.player?.isPlaying == true || app.player?.fetching != nil {
                Button {
                    app.player?.pause()
                } label: {
                    PlayingIndicator()
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Pause \(title)")
            } else {
                Button("Play \(title)", systemImage: "play.fill") { Task { await play() } }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
            }
        }
        .frame(width: 36, height: 36)
        .contentShape(.circle)
    }
}

/// Marks what's playing: four bars that follow the music, from the bass to the treble (the visualizer's spectrum, plan
/// D24, 20 times a second: a small mark needs no more). Still while paused. With Reduce Motion, or over AirPlay with no
/// samples, an animated symbol instead, as the visualizer gives way to the cover there.
/// The accent is read directly, not from `.tint`: track rows are buttons tinted `.primary` so their text isn't all in
/// the accent.
struct PlayingIndicator: View {
    private var app: AppDelegate { .shared }
    @AppStorage(.accentColor) private var accent = Accent.red
    @ScaledMetric private var side: CGFloat = 17
    @State private var spectrum = Spectrum(bands: 4)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if app.player?.fetching != nil {
            // Downloading to play (plan D25).
            ProgressView().controlSize(.small).frame(width: side, height: side).accessibilityLabel("Loading")
        } else if reduceMotion || app.engine?.isOnAirPlay == true {
            Image(systemName: "waveform")
                .foregroundStyle(accent.color)
                .symbolEffect(.variableColor.iterative, isActive: app.player?.isPlaying ?? false)
                .accessibilityLabel("Now playing")
        } else {
            bars
        }
    }

    private var bars: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 20, paused: !(app.player?.isPlaying ?? false))) { timeline in
            let levels = spectrum.levels(
                from: app.engine?.tap, at: app.engine?.elapsed ?? 0, now: timeline.date.timeIntervalSinceReferenceDate)
            Canvas { context, size in
                let unit = size.width / CGFloat(levels.count * 3 - 1)  // bars two units wide, one apart
                for (index, level) in levels.enumerated() {
                    // A stub at −60 dB or below, the full height at −10 dB.
                    let height = size.height * CGFloat(min(max((level + 60) / 50, 0.15), 1))
                    let bar = CGRect(
                        x: CGFloat(index * 3) * unit, y: size.height - height, width: 2 * unit, height: height)
                    context.fill(Path(roundedRect: bar, cornerRadius: unit), with: .color(accent.color))
                }
            }
        }
        .frame(width: side, height: side)
        .onAppear { AudioTap.reading(true) }
        .onDisappear { AudioTap.reading(false) }
        .accessibilityElement()
        .accessibilityLabel("Now playing")
    }
}
