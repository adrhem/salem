import SwiftUI

/// Throwaway D2 spike (docs/plan.md): does AVQueuePlayer play FLAC well enough on a real device?
@main
struct SpikeApp: App {
    @State private var player = SpikePlayer()

    var body: some Scene {
        WindowGroup {
            SpikeView(player: player)
        }
    }
}

struct SpikeView: View {
    let player: SpikePlayer
    @State private var seeking = false

    var body: some View {
        NavigationStack {
            List {
                Section("Now playing") {
                    Text(player.nowPlaying)
                    HStack {
                        Button(player.isPlaying ? "Pause" : "Play", action: player.togglePlayPause)
                        Spacer()
                        Button("10 s to end", action: player.nearEnd)
                        Spacer()
                        Button("Next", action: player.skip)
                    }
                    .buttonStyle(.borderless)
                }
                Section("Folders (play in order, repeat all)") {
                    ForEach(player.folders, id: \.self) { folder in
                        Button(player.name(of: folder)) { player.play(folder) }
                    }
                    Button("Reload", action: player.reload)
                }
                Section("Seek test (criterion 2)") {
                    Button(seeking ? "Running…" : "Run 20 seeks on position-61min.flac") {
                        seeking = true
                        Task {
                            await player.runSeekTest()
                            seeking = false
                        }
                    }
                    .disabled(seeking)
                    if !player.seekReport.isEmpty {
                        Text(player.seekReport)
                    }
                }
                Section("Log (also Documents/spike-log.txt)") {
                    Button("Clear", role: .destructive, action: player.clearLog)
                    ForEach(player.log.suffix(300).reversed(), id: \.self) { line in
                        Text(line).font(.caption.monospaced())
                    }
                }
            }
            .navigationTitle("D2 spike")
        }
        // `-seek-test` runs the seek test at launch, to drive it from the command line.
        .task {
            if CommandLine.arguments.contains("-seek-test") {
                seeking = true
                await player.runSeekTest()
                seeking = false
            }
        }
    }
}
