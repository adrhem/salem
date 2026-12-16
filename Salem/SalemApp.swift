import SalemCore
import SalemPlayback
import SwiftUI

@main
struct SalemApp: App {
    #if os(iOS)
        @UIApplicationDelegateAdaptor private var appDelegate: AppDelegate
    #else
        @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate
    #endif
    @Environment(\.scenePhase) private var scenePhase
    #if os(macOS)
        @AppStorage(MacWindow.floatsKey, store: .salem) private var miniPlayerFloats = true
        @AppStorage(MacWindow.menuBarKey, store: .salem) private var showsInMenuBar = true
    #endif

    var body: some Scene {
        WindowGroup(id: "main") {  // `MacWindow.main`: Window › Salem finds it by this
            RootView().defaultAppStorage(.salem)
        }
        .commands {
            AppCommands(app: appDelegate)
            #if os(macOS)
                InspectorCommands()  // View › Show Inspector, for Now Playing (plan D30)
                MainWindowCommand()
                CommandGroup(replacing: .appInfo) { Button("About Salem") { AboutPanel.show() } }
            #endif
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            switch phase {
            // On launch and on every return to the foreground: files may have been copied in meanwhile.
            case .active:
                appDelegate.syncLibrary()
                appDelegate.syncOtherDevices()
            // The app may be killed from here without notice: save the second (plan D10). What changed here goes to
            // other devices (plan D31).
            case .background:
                appDelegate.player?.save()
                appDelegate.syncOtherDevices()
            default: break
            }
        }
        #if os(macOS)
            Settings {
                MacSettings().defaultAppStorage(.salem)
            }
            // Window › Mini Player (⇧⌘M) and Window › Visualizer (⌘T), as in Music (plan D30); ⌥⌘M is Minimize All.
            Window("Mini Player", id: MacWindow.miniPlayer) {
                MiniPlayerWindow().defaultAppStorage(.salem)
            }
            .windowStyle(.hiddenTitleBar)
            .windowResizability(.contentSize)
            .windowLevel(miniPlayerFloats ? .floating : .normal)
            .keyboardShortcut("m", modifiers: [.shift, .command])
            Window("Visualizer", id: MacWindow.visualizer) {
                VisualizerWindow().defaultAppStorage(.salem)
            }
            .defaultSize(width: 640, height: 480)
            .keyboardShortcut("t")
            Window("Changes", id: MacWindow.changes) {
                if let changes = appDelegate.shownChanges {
                    DevicesChangesView(changes: changes).frame(minWidth: 360, minHeight: 280).defaultAppStorage(.salem)
                }
            }
            .defaultSize(width: 420, height: 440)
            .commandsRemoved()  // not in the Window menu: it opens after an import, or from Last Sync
            .restorationBehavior(.disabled)  // reopened at launch, it would have nothing to show
            // The mini player, from the menu bar; Settings › Appearance takes it out. Written only when it changes: bound
            // straight to `@AppStorage`, the scenes updated endlessly and Salem stopped responding at launch.
            MenuBarExtra(
                "Salem", systemImage: "music.note",
                isInserted: Binding {
                    showsInMenuBar
                } set: {
                    if $0 != showsInMenuBar { showsInMenuBar = $0 }
                }
            ) {
                MiniPlayerWindow(pins: false).defaultAppStorage(.salem)
            }
            .menuBarExtraStyle(.window)
        #endif
    }
}

/// The menu bar's commands and their keyboard shortcuts, on the iPad and the Mac (plan D30): Controls, and Search
/// Library in Edit. Space types a space in a text field: text input comes before a shortcut without modifiers.
private struct AppCommands: Commands {
    let app: AppDelegate
    /// The window in front: Search Library opens its search.
    @FocusedValue(Navigation.self) private var navigation
    #if os(macOS)
        @AppStorage(GridZoom.key, store: .salem) private var gridCoverWidth = GridZoom.standard
    #endif

    var body: some Commands {
        CommandMenu("Controls") {
            if let player = app.player {
                let idle = player.queue?.current == nil
                Button(player.isPlaying ? "Pause" : "Play") { player.togglePlayPause() }
                    .keyboardShortcut(.space, modifiers: [])
                    .disabled(idle)
                Button("Next") { player.next() }
                    .keyboardShortcut(.rightArrow)
                    .disabled(idle)
                Button("Previous") { player.previous() }
                    .keyboardShortcut(.leftArrow)
                    .disabled(idle)
                Divider()
                Toggle(
                    "Shuffle",
                    isOn: Binding {
                        player.rules.shuffle
                    } set: {
                        player.setShuffle($0)
                    }
                )
                .disabled(idle)
                Picker(
                    "Repeat",
                    selection: Binding {
                        player.rules.repeatMode
                    } set: {
                        player.setRepeat($0)
                    }
                ) {
                    Text("Off").tag(RepeatMode.off)
                    Text("All").tag(RepeatMode.all)
                    Text("One").tag(RepeatMode.one)
                }
                .disabled(idle)
            }
        }
        // View: Back, and the grid's zoom and Downloaded Only on the Mac.
        CommandGroup(before: .toolbar) {
            Button("Back") { navigation?.back() }
                .keyboardShortcut("[")
                .disabled(navigation?.canGoBack != true)
            #if os(macOS)
                Button("Zoom In") { gridCoverWidth = GridZoom.zoom(gridCoverWidth, by: 1) }
                    .keyboardShortcut("+")
                    .disabled(!GridZoom.canZoom(gridCoverWidth, by: 1))
                Button("Zoom Out") { gridCoverWidth = GridZoom.zoom(gridCoverWidth, by: -1) }
                    .keyboardShortcut("-")
                    .disabled(!GridZoom.canZoom(gridCoverWidth, by: -1))
                Divider()
                Toggle("Downloaded Only", isOn: Bindable(app).downloadedOnly)
            #endif
            Divider()
        }
        CommandGroup(after: .textEditing) {
            Button("Search Library") { navigation?.search() }
                .keyboardShortcut("f")
                .disabled(navigation == nil)
        }
        // Pull to refresh's place where there's a keyboard (the Mac has no pull).
        CommandGroup(after: .newItem) {
            Button("Sync Library") { Task { await app.refresh() } }
                .keyboardShortcut("r")
            #if os(macOS)
                Button("Import Music\u{2026}") { navigation?.choosingMusic = true }
                    .keyboardShortcut("o")
                    .disabled(navigation == nil)
            #endif
        }
    }
}
