import SalemCore
import SwiftUI

/// The top of a playlist screen: a large cover, its name, and Play (Resume when it picks up where it was left, Pause
/// while it plays) and Shuffle (a new cycle, reshuffled).
struct PlaylistHeader: View {
    let source: PlaylistSource
    let title: String
    let subtitle: String?
    /// What tapping the subtitle does: an album's artist opens their albums. Nil leaves it plain text.
    var showArtist: (() -> Void)?
    let details: String
    /// One cover, or four for a 2×2 one (`PlaylistCover`).
    let artworkIDs: [String]
    var placeholder = "music.note"
    let canPlay: Bool
    private var app: AppDelegate { .shared }
    @State private var resumes = false
    @State private var showsCover = false

    /// The cover a tap shows full screen: the one cover, not a 2×2 one, whose parts are other albums'.
    private var shownCover: String? { artworkIDs.count < 4 ? artworkIDs.first : nil }

    var body: some View {
        // On the Mac, the cover beside the rest, over the table (plan D30); on iOS, above it, in the list.
        #if os(macOS)
            HStack(alignment: .bottom, spacing: 20) {
                cover.frame(width: 180)
                VStack(alignment: .leading, spacing: 4) { texts }
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: 420, alignment: .leading)
                Spacer(minLength: 0)
            }
            .padding(20)
            .task(id: [AnyHashable(source), app.rulesRevision, app.player?.playlist?.source == source]) {
                resumes = app.resumes(source)
            }
        #else
            VStack(spacing: 6) {
                cover.frame(maxWidth: 240).padding(.bottom, 10)
                texts
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .listRowBackground(Color.clear)
            .listRowInsets(.init(top: 8, leading: 0, bottom: 8, trailing: 0))
            // Again for another source (Most Played's periods), after the rules change (onReturn) and when another
            // playlist starts playing.
            .task(id: [AnyHashable(source), app.rulesRevision, app.player?.playlist?.source == source]) {
                resumes = app.resumes(source)
            }
        #endif
    }

    private var cover: some View {
        // Borderless: in a List row, only the cover itself takes the tap.
        Button {
            showsCover = true
        } label: {
            PlaylistCover(
                source: source, title: title, artworkIDs: artworkIDs, size: nil, placeholder: placeholder
            )
            .clipShape(.rect(cornerRadius: 12))
            .shadow(color: .black.opacity(0.2), radius: 12, y: 6)
        }
        .buttonStyle(.borderless)
        .disabled(shownCover == nil)
        .coverActions(app.coverURL(shownCover))
        .accessibilityLabel("Show Cover")
        .coverViewer(app.coverURL(shownCover), isPresented: $showsCover)
    }

    /// The name, the subtitle and details, and Play and Shuffle.
    @ViewBuilder private var texts: some View {
        Text(title).font(.title2.bold())
        if let subtitle, let showArtist {
            // A button, not a link: a NavigationLink in a List row turns the whole row into the link.
            Button(subtitle, action: showArtist)
                .font(.title3)
                .buttonStyle(.borderless)
                .accessibilityHint("Shows their albums")
        } else if let subtitle {
            Text(subtitle).font(.title3).foregroundStyle(.tint)
        }
        Text(details).font(.footnote).foregroundStyle(.secondary)
        DownloadsLabel(source: source).font(.footnote).foregroundStyle(.secondary)
        if canPlay {
            HStack(spacing: 12) {
                // Pause while this playlist plays, or its track downloads to play (plan D25); Play (or Resume)
                // otherwise.
                let here = app.player?.playlist?.source == source
                let loading = here && app.player?.fetching != nil
                let playing = here && app.player?.isPlaying == true || loading
                Button {
                    if playing { app.player?.pause() } else { Task { await app.play(source) } }
                } label: {
                    // White like the title: left alone, the symbol takes the button's own color and vanishes.
                    Label {
                        Text(playing ? "Pause" : resumes ? "Resume" : "Play")
                    } icon: {
                        if loading {
                            ProgressView().tint(.white)
                        } else {
                            Image(systemName: playing ? "pause.fill" : "play.fill")
                        }
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                }
                .accessibilityValue(loading ? "Loading" : "")
                .buttonStyle(.borderedProminent)
                Button {
                    Task { await app.shuffle(source) }
                } label: {
                    Label("Shuffle", systemImage: "shuffle").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
            .controlSize(.large)
            .bold()
            .padding(.top, 10)
        }
    }
}

/// Opens a playlist's rules sheet.
struct RulesButton: View {
    let source: PlaylistSource
    let title: String
    @State private var showsRules = false

    var body: some View {
        Button("Rules", systemImage: "slider.horizontal.3") { showsRules = true }
            .sheet(isPresented: $showsRules) {
                RulesSheet(source: source, title: title)
                    .presentationDetents([.medium, .large])
            }
    }
}

/// A track: its number (an animated mark while it's the current one), title, artist when it differs, and length.
struct TrackRow: View {
    var number: Int?
    let title: String
    let artist: String?
    let duration: TimeInterval
    let isCurrent: Bool
    /// Played earlier in this cycle, in a list shown in play order: dimmed.
    var played = false
    /// False for a track not on this device that can't be downloaded now (plan D25): dimmed, and skipped.
    var available = true
    @AppStorage(.accentColor) private var accent = Accent.red

    var body: some View {
        HStack(spacing: 12) {
            if isCurrent {
                PlayingIndicator().frame(minWidth: 24)
            } else if let number {
                Text("\(number)").monospacedDigit().foregroundStyle(.secondary).frame(minWidth: 24)
            }
            VStack(alignment: .leading) {
                Text(title).foregroundStyle(isCurrent ? accent.color : played ? .secondary : .primary)
                if let artist, !artist.isEmpty {
                    Text(artist).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            Spacer()
            // 0: unknown until downloaded, for some tracks on demand (plan D25).
            let length = duration > 0 ? Duration.seconds(duration).formatted(.time(pattern: .minuteSecond)) : nil
            Text(length ?? "–:––").accessibilityLabel(length ?? String(localized: "Unknown length"))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .lineLimit(1)
        .opacity(available ? 1 : 0.4)
        .accessibilityValue(isCurrent ? "Playing" : !available ? "Not downloaded" : played ? "Played" : "")
    }
}

extension View {
    /// Find in a playlist's screen: a search button in the top bar (with Rules and ···) that opens its field there,
    /// and the system's "No Results" over the list when nothing matches.
    func findInPlaylist(_ query: Binding<String>, noResults: Bool) -> some View {
        modifier(FindInPlaylist(query: query, noResults: noResults))
    }
}

/// `.searchable` minimized to a button, closed by hand. On a screen without a bottom bar (the tab bar is hidden),
/// iOS 27's close button only takes the focus away: the search stays presented and iOS focuses it again a second
/// later, so it can't be closed. Losing the focus without the keyboard's Search key is taken as Close: the text is
/// cleared and the search ends. Checked after a moment, as the Search key's submit and the focus change may come in
/// either order; scrolling keeps the keyboard, so it doesn't close a search either.
private struct FindInPlaylist: ViewModifier {
    @Binding var query: String
    let noResults: Bool
    @State private var isPresented = false
    @FocusState private var focused: Bool
    @State private var submitted = false

    func body(content: Content) -> some View {
        content
            .scrollDismissesKeyboard(.never)
            .searchable(text: $query, isPresented: $isPresented, placement: .toolbar, prompt: "Find in Playlist")
            .searchFocused($focused)
            .minimizedSearch()
            .onSubmit(of: .search) { submitted = true }
            .onChange(of: focused) {
                if focused {
                    submitted = false
                    return
                }
                Task {
                    try? await Task.sleep(for: .milliseconds(300))
                    if !focused, !submitted { (query, isPresented) = ("", false) }
                }
            }
            .overlay { if noResults { ContentUnavailableView.search(text: query) } }
    }
}
