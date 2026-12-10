import SalemCore
import SwiftUI

/// Settings (AGENTS.md, UI copy & Settings): Playback, Sync and Visualizer each open their own screen; Appearance is
/// inline; About last.
struct SettingsView: View {
    @AppStorage(Accent.key) private var accent = Accent.red
    @Environment(Navigation.self) private var navigation

    var body: some View {
        Form {
            Section {
                NavigationLink("Playback") { PlaybackSettings() }
                NavigationLink("Sync") { SyncSettings() }
                NavigationLink("Visualizer") { VisualizerSettings() }
            }
            Section("Appearance") {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Accent Color")
                    AccentPicker(accent: $accent)
                }
            }
            Section("About") {
                LabeledContent("Version", value: Self.version)
                ForEach(SettingsLinks.all, id: \.url) { Link($0.title, destination: $0.url) }
                NavigationLink("Acknowledgements") { Acknowledgements() }
                LabeledContent("Made by", value: "adrhem")
            }
        }
        .navigationTitle("Settings")
        .navigationDestination(isPresented: Bindable(navigation).showsSyncSettings) { SyncSettings() }
    }

    private static let version: String = {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }()
}

/// About's links, in Settings on iOS and in the Mac's About panel.
enum SettingsLinks {
    static let all: [(title: String, url: URL)] = [
        (String(localized: "Source Code"), URL(string: "https://github.com/adrhem/salem")!),
        (String(localized: "MIT License"), URL(string: "https://github.com/adrhem/salem/blob/main/LICENSE")!),
        // docs/privacy.md on GitHub Pages; its path never moves (AGENTS.md, Layout).
        (String(localized: "Privacy Policy"), URL(string: "https://adrhem.github.io/salem/privacy")!),
    ]
}

/// Settings › Playback: the rules every playlist starts with, then ReplayGain.
struct PlaybackSettings: View {
    @AppStorage(PlaybackRules.DefaultsKey.shuffle) private var shuffle = PlaybackRules().shuffle
    @AppStorage(PlaybackRules.DefaultsKey.repeatMode) private var repeatMode = PlaybackRules().repeatMode
    @AppStorage(PlaybackRules.DefaultsKey.onReturn) private var onReturn = PlaybackRules().onReturn
    @AppStorage(PlaybackRules.DefaultsKey.includeSubfolders) private var includeSubfolders =
        PlaybackRules().includeSubfolders
    @AppStorage(PlaybackRules.DefaultsKey.leastPlayedFirst) private var leastPlayedFirst =
        PlaybackRules().leastPlayedFirst
    @AppStorage(AppDelegate.replayGainKey) private var replayGain = true
    #if os(macOS)
        @AppStorage(AppDelegate.matchSampleRateKey) private var matchSampleRate = true
    #endif
    @Environment(AppDelegate.self) private var app

    var body: some View {
        Form {
            Section {
                RulesForm(
                    rules: Binding {
                        PlaybackRules(
                            shuffle: shuffle, repeatMode: repeatMode, onReturn: onReturn,
                            includeSubfolders: includeSubfolders, leastPlayedFirst: leastPlayedFirst)
                    } set: {
                        (shuffle, repeatMode, onReturn, includeSubfolders, leastPlayedFirst) = (
                            $0.shuffle, $0.repeatMode, $0.onReturn, $0.includeSubfolders, $0.leastPlayedFirst
                        )
                    })
            } footer: {
                Text("Default for every playlist. Each can change it in Rules.")
            }
            // Its own section: the footer above is about the rules, which playlists override; this one they don't.
            Section {
                Toggle("ReplayGain", isOn: $replayGain)
                    .onChange(of: replayGain) { app.player?.replayGainChanged() }
            } footer: {
                Text("Lowers loud tracks; whole albums in order.")
            }
            #if os(macOS)
                Section {
                    Toggle("Match Sample Rate", isOn: $matchSampleRate)
                } footer: {
                    Text("Sets the output to each track's rate.")
                }
            #endif
        }
        .navigationTitle("Playback")
    }
}

/// Settings › Sync.
struct SyncSettings: View {
    @AppStorage(AppDelegate.wifiOnlyKey) private var wifiOnly = true
    @AppStorage(AppDelegate.cacheSizeKey) private var cacheSize = 10
    @State private var clearing = false
    @Environment(AppDelegate.self) private var app

    var body: some View {
        Form {
            Section {
                Toggle("Download on Wi-Fi Only", isOn: $wifiOnly)
                    .onChange(of: wifiOnly) { app.sync?.wifiOnly = wifiOnly }  // tracks on demand in or out of reach
            } footer: {
                Text("Won't use cellular or Personal Hotspot.")
            }
            Section {
                Picker("Cache Size", selection: $cacheSize) {
                    ForEach(AppDelegate.cacheSizes, id: \.self) { Text("\($0) GB") }
                }
                .onChange(of: cacheSize) { app.sync?.cacheLimit = AppDelegate.cacheLimit }
                LabeledContent("In Cache", value: (app.sync?.cacheUsed ?? 0).formatted(.byteCount(style: .file)))
                Button("Clear Cache", role: .destructive) { clearing = true }
                    .tint(.red)  // red whatever the accent
                    .disabled((app.sync?.cacheUsed ?? 0) == 0)
                    .confirmationDialog(
                        "Tracks download again as they play. The one playing and the next two stay.",
                        isPresented: $clearing, titleVisibility: .visible
                    ) {
                        Button("Clear Cache", role: .destructive) { Task { await app.sync?.clearCache() } }
                    }
            } footer: {
                Text("Folders kept downloaded don't count.")
            }
            OtherDevicesSection()
            SyncedKindsSection()
        }
        .navigationTitle("Sync")
    }
}

/// The licenses of the software Salem includes, read from the bundled THIRD_PARTY_NOTICES.md: each `## Name` section
/// and the license in its code block.
struct Acknowledgements: View {
    static let notices: [(name: String, license: String)] = {
        guard let url = Bundle.main.url(forResource: "THIRD_PARTY_NOTICES", withExtension: "md"),
            let text = try? String(contentsOf: url, encoding: .utf8)
        else { return [] }
        return text.components(separatedBy: "\n## ").dropFirst().map { section in
            let name = section.prefix { $0 != "\n" }
            let blocks = section.components(separatedBy: "```")
            let license = blocks.count > 1 ? blocks[1] : ""
            return (String(name), license.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }()

    var body: some View {
        Form {
            ForEach(Self.notices, id: \.name) { notice in
                Section(notice.name) {
                    Text(notice.license).font(.footnote).textSelection(.enabled)
                }
            }
        }
        .navigationTitle("Acknowledgements")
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
