import SalemCore
import SalemLibrary
import SwiftUI

/// A playlist's tracks on the Mac, where iOS lists them (plan D30): columns that hide (the header's context menu),
/// remembered for every table; a double click plays; several rows selected share the context menu. No sorting by
/// column: the order is the playlist's rule (D10), or the order it plays in when shuffled (D21).
struct TrackTable: View {
    struct Row: Identifiable {
        let id: TrackID
        /// The track number, rank or position shown in "#".
        var number: Int?
        /// Nil when its file isn't on this Mac (a custom playlist's).
        let track: Track?
        /// Shown instead of the track's: a folder's track untagged shows its file's name.
        var title: String?
        /// Played earlier in this cycle, in a list shown in play order: dimmed.
        var played = false
        /// What `detailTitle`'s column shows: plays, a subfolder.
        var detail: String?
    }

    let rows: [Row]
    /// What a double click plays, from the track clicked.
    let source: PlaylistSource
    /// A column of each row's `detail`, under this title; none when nil.
    var detailTitle: LocalizedStringKey?
    /// A custom playlist's: takes tracks out of it.
    var remove: (([TrackID]) -> Void)?
    /// A custom playlist's, in its own order: puts the tracks dragged before another one.
    var move: ((_ tracks: [TrackID], _ before: TrackID) -> Void)?
    private var app: AppDelegate { .shared }
    @AppStorage(Accent.key) private var accent = Accent.red
    @AppStorage(AppDelegate.replayGainKey) private var replayGain = true
    @State private var selection: Set<TrackID> = []
    /// Which columns show and their widths, saved as JSON (`TableColumnCustomization` is Codable): read once, as the
    /// table appears, and written on each change.
    @AppStorage("trackTable.columns") private var savedColumns = Data()
    @State private var columns = TableColumnCustomization<Row>()

    var body: some View {
        Table(of: Row.self, selection: $selection, columnCustomization: $columns) {
            TableColumn("#") { row in number(row) }
                .width(min: 28, ideal: 32, max: 48)
                .customizationID("number")
            TableColumn("Title") { row in
                Text(
                    row.track == nil
                        ? String(localized: "Not on This iPhone")  // "Not on This Mac" (a variation)
                        : row.title ?? row.track?.title ?? String(localized: "Untitled")
                )
                .foregroundStyle(style(row))
            }
            // Readable by default; a narrow window scrolls sideways rather than cutting every name short.
            .width(min: 150, ideal: 280)
            .customizationID("title")
            TableColumn("Artist") { row in Text(row.track?.artist ?? "").foregroundStyle(.secondary) }
                .width(min: 110, ideal: 200)
                .customizationID("artist")
            TableColumn("Album") { row in Text(row.track?.album ?? "").foregroundStyle(.secondary) }
                .width(min: 110, ideal: 200)
                .customizationID("album")
            if let detailTitle {
                TableColumn(detailTitle) { row in Text(row.detail ?? "").foregroundStyle(.secondary) }
                    .customizationID("detail")
            }
            TableColumn("Format") { row in
                Text(row.track?.format?.quality ?? "").foregroundStyle(.secondary)
            }
            .customizationID("format")
            TableColumn("ReplayGain") { row in
                Text(row.track.flatMap { ReplayGain(tags: $0.tags).track }.map(Self.decibels) ?? "")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .customizationID("replayGain")
            .defaultVisibility(.hidden)
            TableColumn("Time") { row in
                // 0: unknown until downloaded, for some tracks on demand (plan D25).
                let duration = row.track?.duration ?? 0
                Text(duration > 0 ? Duration.seconds(duration).formatted(.time(pattern: .minuteSecond)) : "–:––")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .width(min: 44, ideal: 52, max: 72)
            .customizationID("time")
        } rows: {
            ForEach(rows) { row in
                if let move {
                    TableRow(row)
                        .draggable(row.id)
                        .dropDestination(for: String.self) { dragged in move(dragged, row.id) }
                } else {
                    TableRow(row)
                }
            }
        }
        .contextMenu(forSelectionType: TrackID.self) { ids in
            menu(inOrder(ids))
        } primaryAction: { ids in
            guard let first = inOrder(ids).first, rows.first(where: { $0.id == first })?.track != nil else { return }
            Task { await app.play(source, startingAt: first) }
        }
        // The Delete key, in a custom playlist; disabled elsewhere.
        .onDeleteCommand(perform: remove.map { remove in { remove(inOrder(selection)) } })
        .onAppear {
            columns = (try? JSONDecoder().decode(TableColumnCustomization<Row>.self, from: savedColumns)) ?? .init()
        }
        .onChange(of: columns) { savedColumns = (try? JSONEncoder().encode(columns)) ?? Data() }
    }

    @ViewBuilder private func number(_ row: Row) -> some View {
        if app.isCurrent(row.id) {
            PlayingIndicator()
        } else if let number = row.number {
            Text("\(number)").monospacedDigit().foregroundStyle(.secondary)
        }
    }

    private func style(_ row: Row) -> AnyShapeStyle {
        if app.isCurrent(row.id) { return AnyShapeStyle(accent.color) }
        if row.track == nil || !app.canPlay(row.id) { return AnyShapeStyle(.tertiary) }
        return row.played ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary)
    }

    @ViewBuilder private func menu(_ ids: [TrackID]) -> some View {
        if ids.count == 1, let id = ids.first {
            PlayNextButton(source: source, track: id)
        }
        if !ids.isEmpty {
            AddToPlaylistMenu(addition: .tracks(ids), excluding: remove == nil ? nil : source)
        }
        if ids.count == 1, let id = ids.first {
            GoToButtons(track: id, source: source)
        }
        if let remove, !ids.isEmpty {
            Divider()
            Button("Remove from Playlist", systemImage: "minus.circle", role: .destructive) { remove(ids) }
        }
    }

    /// The selection in the table's order: a Set has none.
    private func inOrder(_ ids: Set<TrackID>) -> [TrackID] {
        rows.map(\.id).filter(ids.contains)
    }

    /// "−6.20"
    private static func decibels(_ gain: Double) -> String {
        gain.formatted(.number.precision(.fractionLength(2)).sign(strategy: .always()))
    }
}
