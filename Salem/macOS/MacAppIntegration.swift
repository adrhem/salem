import AppKit
import Observation
import SalemCore
import SalemPlayback
import SwiftUI

/// macOS-only `AppDelegate` integration: Dock/menu bar icon & playback menu, lifecycle hooks, and Core Audio output
/// device & sample rate management (plans D30, D36).
extension AppDelegate {
    /// Before the first window, as on iOS: its views read the player.
    func applicationDidFinishLaunching(_ notification: Notification) {
        showIcon()
    }

    /// The Dock's icon while Salem runs (the app's own once it quits): the one picked in Appearance (plan D36), and
    /// a profile's name on a red tag over it. Drawn, since the Dock's own badge didn't show.
    func showIcon() {
        let choice = IconChoice.current
        NSApp.applicationIconImage = nil  // the app's own
        if choice != .standard { NSApp.applicationIconImage = Self.icon(choice) }
        guard let profile = Self.profile else { return }
        let icon = NSApp.applicationIconImage ?? NSImage()
        let side = icon.size.height
        let tag = NSAttributedString(
            string: profile.uppercased(),
            attributes: [.font: NSFont.boldSystemFont(ofSize: side * 0.16), .foregroundColor: NSColor.white])
        NSApp.applicationIconImage = NSImage(size: icon.size, flipped: false) { rect in
            icon.draw(in: rect)
            let text = tag.size()
            let capsule = NSRect(
                x: (rect.width - text.width) / 2 - side * 0.05, y: side * 0.04,
                width: text.width + side * 0.1, height: text.height + side * 0.02)
            NSColor.systemRed.setFill()
            NSBezierPath(roundedRect: capsule, xRadius: capsule.height / 2, yRadius: capsule.height / 2).fill()
            tag.draw(at: NSPoint(x: capsule.minX + side * 0.05, y: capsule.minY + side * 0.01))
            return true
        }
    }

    /// `choice` as a Mac icon: on macOS's icon grid, a rounded square 824 of 1024 points wide in the middle.
    private static func icon(_ choice: IconChoice) -> NSImage {
        NSImage(size: NSSize(width: 512, height: 512), flipped: false) { rect in
            let square = rect.insetBy(dx: rect.width * 100 / 1024, dy: rect.height * 100 / 1024)
            let radius = square.width * 0.225
            let (top, bottom) = choice.background.gradient
            let colors = [bottom, top].map { NSColor(srgbRed: $0.red, green: $0.green, blue: $0.blue, alpha: 1) }
            NSGradient(starting: colors[0], ending: colors[1])?.draw(
                in: NSBezierPath(roundedRect: square, xRadius: radius, yRadius: radius), angle: 90)
            let margin = square.width * (1 - IconChoice.artScale) / 2
            NSImage(named: "IconArt/\(choice.art.rawValue)")?.draw(in: square.insetBy(dx: margin, dy: margin))
            return true
        }
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        launch()
        watchMenuBarIcon()
        NSApplication.shared.registerForRemoteNotifications()  // silent pushes from iCloud
    }

    /// Another device synced through iCloud (plan D31).
    func application(_ application: NSApplication, didReceiveRemoteNotification userInfo: [String: Any]) {
        if DeviceSyncCoordinator.isDevicesPush(userInfo as [AnyHashable: Any]) { devices.sync() }
    }

    /// The Mac's scenes stay active while their windows show, so a return to Salem syncs here (plan D31).
    func applicationDidBecomeActive(_ notification: Notification) {
        devices.sync()
    }

    /// Quitting doesn't take the scenes to the background: save the second here (plan D10).
    func applicationWillTerminate(_ notification: Notification) {
        player?.save()
    }

    /// The Dock icon's menu, as Music's: the playback menu.
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = playbackMenu()
        return menu.items.isEmpty ? nil : menu
    }

    /// "Match Sample Rate" in Settings › Playback (plan D30), on unless turned off.
    static var matchesSampleRate: Bool {
        UserDefaults.salem.bool(for: .matchSampleRate, default: true)
    }

    /// Sends the music to `outputRoute`, again whenever the device picked changes, is unplugged or returns, and at
    /// each play or pause: the engine moves to the system's output by itself when its device fails mid-track, and a
    /// device that stays listed gets the music back at the next Play.
    func route(_ engine: AVQueuePlayerEngine, of player: PlaybackController) {
        Task { [weak self] in
            for await (device, _) in Observations({ (self?.outputRoute?.id, player.isPlaying) })
            where engine.outputDevice != device {
                engine.outputDevice = device
            }
        }
    }

    /// Sets the output device (`outputRoute`) to each track's rate as it starts playing (plan D30), or as the music
    /// moves to another device: not while paused, so opening Salem doesn't change the rate under another app's
    /// music. The device stays at the last rate after quitting, as the system leaves it.
    func matchSampleRate(of player: PlaybackController) {
        Task { [weak self] in
            var matched: (TrackID, String?)?
            for await (id, playing, device) in Observations({
                (player.queue?.current, player.isPlaying, self?.outputRoute)
            }) {
                guard playing, let id, matched.map({ $0 != (id, device?.id) }) ?? true, Self.matchesSampleRate,
                    let rate = self?.track(id)?.format?.sampleRate
                else { continue }
                matched = (id, device?.id)
                OutputSampleRate.match(Double(rate), on: device)
            }
        }
    }

    /// The Dock's and the menu bar icon's: the track, then Play or Pause, Next and Previous (`PlaybackMenuItems`
    /// in SwiftUI's context menus). Empty while nothing is loaded.
    private func playbackMenu() -> NSMenu {
        let menu = NSMenu()
        guard let player, let id = player.queue?.current else { return menu }
        if let track = track(id) {
            // No action: shown dimmed, as a heading.
            let title = [track.title ?? String(localized: "Untitled"), track.artist].compactMap(\.self)
            menu.addItem(withTitle: title.joined(separator: " — "), action: nil, keyEquivalent: "")
            menu.addItem(.separator())
        }
        let pauses = player.isPlaying || player.fetching != nil
        add(
            [
                (pauses ? String(localized: "Pause") : String(localized: "Play"), #selector(playPause)),
                (String(localized: "Next"), #selector(nextTrack)),
                (String(localized: "Previous"), #selector(previousTrack)),
            ], to: menu)
        return menu
    }

    private func add(_ items: [(String, Selector)], to menu: NSMenu) {
        for (title, action) in items {
            menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
        }
    }

    /// A right click, or a Control-click, on the menu bar's icon opens the playback menu and the ways to the
    /// windows; a click opens the mini player (`SalemApp`). `MenuBarExtra` has no menu of its own for that.
    private func watchMenuBarIcon() {
        NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown, .leftMouseDown]) { event in
            // A local monitor runs on the main thread, with the event.
            nonisolated(unsafe) let event = event
            let handled = MainActor.assumeIsolated {
                // ponytail: the icon's window is told by AppKit's private class name; were it renamed, a right
                // click would open the mini player, as a click does.
                guard event.type == .rightMouseDown || event.modifierFlags.contains(.control),
                    let window = event.window, NSStringFromClass(type(of: window)) == "NSStatusBarWindow",
                    let view = window.contentView, let app = AppDelegate.shared
                else { return false }
                let menu = app.playbackMenu()
                if !menu.items.isEmpty { menu.addItem(.separator()) }
                app.add(
                    [
                        (String(localized: "Show Main Window"), #selector(AppDelegate.showMainWindow)),
                        (String(localized: "Visualizer in Full Screen"), #selector(AppDelegate.showVisualizer)),
                    ], to: menu)
                // Under the icon, as its menu would be.
                menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.isFlipped ? view.bounds.maxY : 0), in: view)
                return true
            }
            return handled ? nil : event
        }
    }

    @objc private func playPause() { player?.togglePlayPause() }
    @objc private func nextTrack() { player?.next() }
    @objc private func previousTrack() { player?.previous() }
    @objc private func showMainWindow() { openWindow.map(MacWindow.showMain) }
    @objc private func showVisualizer() { openWindow.map(MacWindow.showVisualizerFullScreen) }
}
