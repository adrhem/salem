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

/// The four rules of plan D10, each with one line of explanation, worded the same in a playlist's sheet and in
/// Settings.
struct RulesForm: View {
    @Binding var rules: PlaybackRules
    /// Include Subfolders only means something for a folder.
    var showsSubfolders = true

    var body: some View {
        Toggle(isOn: $rules.shuffle) {
            Text("Shuffle")
        }
        Choice(title: "Repeat", explanation: "What happens when the last track ends.", selection: $rules.repeatMode) {
            Text("Off").tag(RepeatMode.off)
            Text("All").tag(RepeatMode.all)
            Text("One").tag(RepeatMode.one)
        }
        Choice(
            title: "When You Come Back",
            explanation: rules.onReturn == .resume
                ? "Picks up at the same track and second."
                : "Starts a new cycle, reshuffled when shuffle is on, never with the last track played.",
            selection: $rules.onReturn
        ) {
            Text("Resume").tag(ReturnBehavior.resume)
            Text("Start Over").tag(ReturnBehavior.newCycle)
        }
        if showsSubfolders {
            Toggle(isOn: $rules.includeSubfolders) {
                Text("Include Subfolders")
                Text("Also plays the folders inside (e.g., an artist's folder plays every album).")
            }
        }
    }

    /// A rule with a few options: its name, a line about it, and the options side by side.
    private struct Choice<Value: Hashable, Options: View>: View {
        let title: String
        let explanation: String
        @Binding var selection: Value
        @ViewBuilder let options: () -> Options

        var body: some View {
            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    Text(explanation).font(.subheadline).foregroundStyle(.secondary)
                }
                Picker(title, selection: $selection, content: options)
                    .pickerStyle(.segmented)
                    .labelsHidden()
            }
            .padding(.vertical, 4)
        }
    }
}

/// One playlist's rules, saved as they change. A playlist never played is created with them.
struct RulesSheet: View {
    let source: PlaylistSource
    let title: String
    @Environment(AppDelegate.self) private var app
    @Environment(\.dismiss) private var dismiss
    @AppStorage(Accent.key) private var accent = Accent.red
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
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                Button("Done", systemImage: "checkmark", role: .confirm) { dismiss() }
            }
        }
        .tint(accent.color)
        .task {
            rules = (try? app.scanner?.database.savedPlaylist(for: source))?.rules ?? .appDefaults
        }
        .onChange(of: rules) { old, new in
            guard old != nil, let new else { return }  // not the first load
            Task { await app.setRules(new, of: source) }
        }
    }
}

/// App-wide settings: the rules new playlists start with, and the accent color.
struct SettingsView: View {
    @AppStorage(PlaybackRules.DefaultsKey.shuffle) private var shuffle = PlaybackRules().shuffle
    @AppStorage(PlaybackRules.DefaultsKey.repeatMode) private var repeatMode = PlaybackRules().repeatMode
    @AppStorage(PlaybackRules.DefaultsKey.onReturn) private var onReturn = PlaybackRules().onReturn
    @AppStorage(PlaybackRules.DefaultsKey.includeSubfolders) private var includeSubfolders =
        PlaybackRules().includeSubfolders
    @AppStorage(Accent.key) private var accent = Accent.red
    @AppStorage(AppDelegate.wifiOnlyKey) private var wifiOnly = true

    var body: some View {
        Form {
            Section {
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
            } header: {
                Text("Defaults for New Playlists")
            } footer: {
                Text(
                    "Every folder or album you play starts with these rules. Change any playlist's own from its Rules button."
                )
            }
            Section {
                Toggle("Wi-Fi Only", isOn: $wifiOnly)
            } header: {
                Text("Sync")
            } footer: {
                Text("Downloads from your servers wait for Wi-Fi: cellular data and personal hotspots aren't used.")
            }
            Section("Accent Color") {
                AccentPicker(accent: $accent)
            }
        }
        .navigationTitle("Settings")
    }
}

/// The accent colors as swatches, the chosen one checked.
struct AccentPicker: View {
    @Binding var accent: Accent

    var body: some View {
        HStack {
            ForEach(Accent.allCases, id: \.self) { option in
                Button {
                    accent = option
                } label: {
                    Circle()
                        .fill(option.color)
                        .frame(width: 28, height: 28)
                        .overlay {
                            if option == accent {
                                Image(systemName: "checkmark").font(.caption.bold()).foregroundStyle(.white)
                            }
                        }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(option.rawValue.capitalized)
                .accessibilityAddTraits(option == accent ? .isSelected : [])
                if option != Accent.allCases.last { Spacer(minLength: 0) }
            }
        }
        .padding(.vertical, 4)
    }
}
