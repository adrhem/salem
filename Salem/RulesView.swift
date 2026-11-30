import SalemCore
import SwiftUI

/// The app-wide defaults a new playlist starts with (plan D15), as Settings edits them. Unset keys fall back to
/// `PlaybackRules()`.
extension PlaybackRules {
    enum DefaultsKey {
        static let shuffle = "defaultShuffle"
        static let repeatMode = "defaultRepeatMode"
        static let onReturn = "defaultOnReturn"
        static let includeSubfolders = "defaultIncludeSubfolders"
    }

    static var appDefaults: PlaybackRules {
        let defaults = UserDefaults.standard
        let fallback = PlaybackRules()
        return PlaybackRules(
            shuffle: defaults.object(forKey: DefaultsKey.shuffle) as? Bool ?? fallback.shuffle,
            repeatMode: defaults.string(forKey: DefaultsKey.repeatMode).flatMap(RepeatMode.init) ?? fallback.repeatMode,
            onReturn: defaults.string(forKey: DefaultsKey.onReturn).flatMap(ReturnBehavior.init) ?? fallback.onReturn,
            includeSubfolders: defaults.object(forKey: DefaultsKey.includeSubfolders) as? Bool
                ?? fallback.includeSubfolders)
    }
}

/// The four rules of plan D10, worded the same in a playlist's sheet and in Settings.
struct RulesForm: View {
    @Binding var rules: PlaybackRules
    /// Include Subfolders only means something for a folder.
    var showsSubfolders = true

    var body: some View {
        Section {
            Toggle("Shuffle", isOn: $rules.shuffle)
            Picker("Repeat", selection: $rules.repeatMode) {
                Text("Off").tag(RepeatMode.off)
                Text("All").tag(RepeatMode.all)
                Text("One").tag(RepeatMode.one)
            }
        }
        Section {
            Picker("When You Come Back", selection: $rules.onReturn) {
                Text("Resume").tag(ReturnBehavior.resume)
                Text("Start Over").tag(ReturnBehavior.newCycle)
            }
        } footer: {
            Text(
                rules.onReturn == .resume
                    ? "Picks up at the same track and second."
                    : "Starts a new cycle, reshuffled when shuffle is on, never with the last track played.")
        }
        if showsSubfolders {
            Section {
                Toggle("Include Subfolders", isOn: $rules.includeSubfolders)
            } footer: {
                Text("Also plays the folders inside, so an artist's folder plays every album.")
            }
        }
    }
}

/// One playlist's rules, saved as they change. A playlist never played is created with them.
struct RulesSheet: View {
    let source: PlaylistSource
    let title: String
    @Environment(AppDelegate.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var rules: PlaybackRules?

    var body: some View {
        NavigationStack {
            Form {
                if let rules {
                    RulesForm(
                        rules: Binding {
                            rules
                        } set: {
                            self.rules = $0
                        },
                        showsSubfolders: { if case .folder = source { true } else { false } }())
                    Section {
                        Button("Use App Defaults") { self.rules = .appDefaults }
                            .disabled(rules == .appDefaults)
                    }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                Button("Done", systemImage: "checkmark", role: .confirm) { dismiss() }
            }
        }
        .task {
            rules = (try? app.scanner?.database.savedPlaylist(for: source))?.rules ?? .appDefaults
        }
        .onChange(of: rules) { old, new in
            guard old != nil, let new else { return }  // not the first load
            Task { await app.setRules(new, of: source) }
        }
    }
}

/// App-wide settings: the rules new playlists start with.
struct SettingsView: View {
    @AppStorage(PlaybackRules.DefaultsKey.shuffle) private var shuffle = PlaybackRules().shuffle
    @AppStorage(PlaybackRules.DefaultsKey.repeatMode) private var repeatMode = PlaybackRules().repeatMode
    @AppStorage(PlaybackRules.DefaultsKey.onReturn) private var onReturn = PlaybackRules().onReturn
    @AppStorage(PlaybackRules.DefaultsKey.includeSubfolders) private var includeSubfolders =
        PlaybackRules().includeSubfolders

    var body: some View {
        Form {
            Section {
            } header: {
                Text("New Playlists")
            } footer: {
                Text("Each playlist keeps its own rules once played; changing these doesn't change those.")
            }
            RulesForm(
                rules: Binding {
                    PlaybackRules(
                        shuffle: shuffle, repeatMode: repeatMode, onReturn: onReturn,
                        includeSubfolders: includeSubfolders)
                } set: {
                    (shuffle, repeatMode, onReturn, includeSubfolders) = (
                        $0.shuffle, $0.repeatMode, $0.onReturn, $0.includeSubfolders
                    )
                })
        }
        .navigationTitle("Settings")
    }
}

/// A playlist screen's toolbar buttons: its rules, and Play, which says Resume when it picks up where it was left.
struct PlaylistActions: View {
    let source: PlaylistSource
    let title: String
    @Environment(AppDelegate.self) private var app
    @State private var showsRules = false
    @State private var resumes = false

    var body: some View {
        Button("Rules", systemImage: "slider.horizontal.3") { showsRules = true }
        Button(resumes ? "Resume" : "Play", systemImage: "play.fill") {
            Task { await app.play(source) }
        }
        .sheet(isPresented: $showsRules) {
            RulesSheet(source: source, title: title)
                .presentationDetents([.medium, .large])
        }
        // Again after the sheet closes (onReturn may have changed) and when another playlist starts playing.
        .task(id: [showsRules, app.player?.playlist?.source == source]) {
            resumes = app.resumes(source)
        }
    }
}
