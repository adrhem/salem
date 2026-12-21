import SalemCore
import SwiftUI

/// The app-wide defaults a new playlist starts with (plan D15), as Settings edits them. Unset keys fall back to
/// `PlaybackRules()`.
extension PlaybackRules {
    static var appDefaults: PlaybackRules {
        let defaults = UserDefaults.salem
        let fallback = PlaybackRules()
        return PlaybackRules(
            shuffle: defaults.bool(for: .defaultShuffle, default: fallback.shuffle),
            repeatMode: defaults.string(for: .defaultRepeatMode).flatMap(RepeatMode.init) ?? fallback.repeatMode,
            onReturn: defaults.string(for: .defaultOnReturn).flatMap(ReturnBehavior.init) ?? fallback.onReturn,
            includeSubfolders: defaults.bool(for: .defaultIncludeSubfolders, default: fallback.includeSubfolders),
            leastPlayedFirst: defaults.bool(for: .defaultLeastPlayedFirst, default: fallback.leastPlayedFirst))
    }
}

/// The rules of plan D10 (and Phase 10's least played first), worded the same in a playlist's sheet and in Settings.
struct RulesForm: View {
    @Binding var rules: PlaybackRules
    /// Play Subfolders only means something for a folder.
    var showsSubfolders = true

    var body: some View {
        Toggle("Shuffle", isOn: $rules.shuffle)
        if rules.shuffle {
            Toggle("Least Played First", isOn: $rules.leastPlayedFirst)
        }
        Picker("Repeat", selection: $rules.repeatMode) {
            Text("Off").tag(RepeatMode.off)
            Text("All").tag(RepeatMode.all)
            Text("One").tag(RepeatMode.one)
        }
        Toggle(
            "Resume Where You Left Off",
            isOn: Binding {
                rules.onReturn == .resume
            } set: {
                rules.onReturn = $0 ? .resume : .newCycle
            })
        if showsSubfolders {
            Toggle(isOn: $rules.includeSubfolders) {
                Text("Play Subfolders")
                Text("Includes tracks in nested folders.")
            }
        }
    }
}

/// One playlist's rules, saved as they change. A playlist never played is created with them.
struct RulesSheet: View {
    let source: PlaylistSource
    let title: String
    private var app: AppDelegate { .shared }
    @Environment(\.dismiss) private var dismiss
    @AppStorage(.accentColor) private var accent = Accent.red
    @State private var rules: PlaybackRules?

    var body: some View {
        NavigationStack {
            Form {
                if let rules {
                    Section {
                        RulesForm(
                            rules: Binding {
                                rules
                            } set: {
                                self.rules = $0
                            },
                            showsSubfolders: { if case .folder = source { true } else { false } }())
                    }
                    Section {
                        Button("Use App Defaults") { self.rules = .appDefaults }
                            .disabled(rules == .appDefaults)
                    }
                }
            }
            .navigationTitle(title)
            .inlineNavigationTitle()
            .toolbar {
                Button("Done", systemImage: "checkmark", role: .confirm) { dismiss() }
            }
        }
        .tint(accent.color)
        .task {
            rules = app.read("Playlist rules") { try $0.savedPlaylist(for: source) }?.rules ?? .appDefaults
        }
        .onChange(of: rules) { old, new in
            guard old != nil, let new else { return }  // not the first load
            Task { await app.setRules(new, of: source) }
        }
    }
}
