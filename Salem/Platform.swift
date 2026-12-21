import AVKit
import SwiftUI
import UniformTypeIdentifiers

#if os(iOS)
    import UIKit
#else
    import AppKit
#endif

// What differs between iOS and the Mac (plan D30), in one place: views call these and stay free of `#if`.

enum Platform {
    #if os(macOS)
        static let isMac = true
    #else
        static let isMac = false
    #endif

    /// The highest frame rate the screen supports, for the visualizer's frame rate picker.
    @MainActor static var maxFrameRate: Int {
        #if os(iOS)
            let screen = UIApplication.shared.connectedScenes.lazy.compactMap { ($0 as? UIWindowScene)?.screen }.first
            return screen?.maximumFramesPerSecond ?? 60
        #else
            return NSScreen.main?.maximumFramesPerSecond ?? 60
        #endif
    }

    /// The device the app runs on, for its own music: "On This iPad" beside an iPad.
    @MainActor static var deviceSymbol: String {
        #if os(iOS)
            UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        #else
            "laptopcomputer"
        #endif
    }

    /// Reveals a folder in Finder on the Mac; a no-op on iOS.
    @MainActor static func openInFinder(_ url: URL) {
        #if os(macOS)
            NSWorkspace.shared.open(url)
        #endif
    }
}

/// "Show in Finder" on the Mac; nothing on iOS.
struct ShowInFinderButton: View {
    let title: LocalizedStringKey
    let url: URL

    init(_ title: LocalizedStringKey = "Show in Finder", url: URL) {
        self.title = title
        self.url = url
    }

    var body: some View {
        #if os(macOS)
            Button(title, systemImage: "folder") { Platform.openInFinder(url) }
        #endif
    }
}

/// An AirPlay button: the system's route picker, in the accent while playing somewhere else.
#if os(iOS)
    struct AirPlayButton: UIViewRepresentable {
        let activeTint: Color

        func makeUIView(context: Context) -> AVRoutePickerView {
            let picker = AVRoutePickerView()
            picker.prioritizesVideoDevices = false
            picker.tintColor = .secondaryLabel
            picker.accessibilityLabel = String(localized: "AirPlay")
            return picker
        }

        func updateUIView(_ picker: AVRoutePickerView, context: Context) {
            picker.activeTintColor = UIColor(activeTint)
        }
    }
#else
    struct AirPlayButton: NSViewRepresentable {
        let activeTint: Color

        func makeNSView(context: Context) -> AVRoutePickerView {
            let picker = AVRoutePickerView()
            picker.isRoutePickerButtonBordered = false
            picker.setRoutePickerButtonColor(.secondaryLabelColor, for: .normal)
            picker.setAccessibilityLabel(String(localized: "AirPlay"))
            return picker
        }

        func updateNSView(_ picker: AVRoutePickerView, context: Context) {
            picker.setRoutePickerButtonColor(NSColor(activeTint), for: .active)
        }
    }
#endif

/// The system pasteboard.
enum Pasteboard {
    @MainActor static func copy(_ data: Data, as type: UTType) {
        #if os(iOS)
            UIPasteboard.general.setData(data, forPasteboardType: type.identifier)
        #else
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setData(data, forType: NSPasteboard.PasteboardType(type.identifier))
        #endif
    }
}

/// An image read from a file, decoded off the main thread by the caller.
#if os(iOS)
    typealias PlatformImage = UIImage
#else
    typealias PlatformImage = NSImage
#endif

extension Image {
    init(platformImage image: PlatformImage) {
        #if os(iOS)
            self.init(uiImage: image)
        #else
            self.init(nsImage: image)
        #endif
    }
}

extension ToolbarItemPlacement {
    /// The navigation bar's trailing end on iOS; the toolbar's primary place on the Mac.
    static var trailing: Self {
        #if os(iOS)
            .topBarTrailing
        #else
            .primaryAction
        #endif
    }
}

extension View {
    /// A small title in the navigation bar on iOS; the Mac's titles are always in the window's toolbar.
    func inlineNavigationTitle() -> some View {
        #if os(iOS)
            navigationBarTitleDisplayMode(.inline)
        #else
            self
        #endif
    }
}

extension View {
    /// Playlists take the whole screen on iOS, without the tab bar; the Mac has none.
    func hidesTabBar() -> some View {
        #if os(iOS)
            toolbarVisibility(.hidden, for: .tabBar)
        #else
            self
        #endif
    }

    /// The search field shrinks to a button in the bottom bar on iOS.
    func minimizedSearch() -> some View {
        #if os(iOS)
            searchToolbarBehavior(.minimize)
        #else
            self
        #endif
    }

    /// The pointer's highlight on the iPad; a Mac's pointer has none.
    func hoverHighlight() -> some View {
        #if os(iOS)
            hoverEffect()
        #else
            self
        #endif
    }

    /// The Mac's toolbar has a Back button of its own, ahead of the player (`MacRoot`).
    func backButtonHiddenOnMac() -> some View {
        #if os(macOS)
            navigationBarBackButtonHidden()
        #else
            self
        #endif
    }

    /// A sheet's size on the Mac, where a sheet is as large as its content and a list or form has none of its own.
    func sheetSizeOnMac(width: CGFloat = 520, height: CGFloat = 480) -> some View {
        #if os(macOS)
            frame(minWidth: width, idealWidth: width, minHeight: height, idealHeight: height)
        #else
            self
        #endif
    }

    /// The keyboard for an address.
    func urlKeyboard() -> some View {
        #if os(iOS)
            keyboardType(.URL)
        #else
            self
        #endif
    }

    /// Full screen on iOS; a sheet on the Mac, which has no full-screen cover.
    func fullScreenOrSheet<Content: View>(
        isPresented: Binding<Bool>, macMinWidth: CGFloat = 600, macMinHeight: CGFloat = 600,
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        #if os(iOS)
            fullScreenCover(isPresented: isPresented, content: content)
        #else
            sheet(isPresented: isPresented) {
                content().frame(minWidth: macMinWidth, minHeight: macMinHeight)
            }
        #endif
    }

    func noAutocapitalization() -> some View {
        #if os(iOS)
            textInputAutocapitalization(.never)
        #else
            self
        #endif
    }
}

extension LetterIndex {
    /// A strip for a finger: on the Mac, the scroll bar, sorting and Search cover it, and it sat under the scroll bar.
    static var isAvailable: Bool {
        #if os(iOS)
            true
        #else
            false
        #endif
    }
}

extension SearchFieldPlacement {
    /// Under the title, always shown, on iOS; in the toolbar on the Mac.
    static var libraryDrawer: Self {
        #if os(iOS)
            .navigationBarDrawer(displayMode: .always)
        #else
            .toolbar
        #endif
    }
}

extension Color {
    /// Behind grouped content: the iPhone's grouped background, the Mac's window.
    static var groupedBackground: Color {
        #if os(iOS)
            Color(.systemGroupedBackground)
        #else
            Color(nsColor: .windowBackgroundColor)
        #endif
    }

    /// A card on `groupedBackground`.
    static var secondaryGroupedBackground: Color {
        #if os(iOS)
            Color(.secondarySystemGroupedBackground)
        #else
            Color(nsColor: .controlBackgroundColor)
        #endif
    }
}

/// A cover decoded off the main actor, downscaled to `maxPixels` on its longer side when given.
#if os(iOS)
    func decodedImage(_ url: URL, maxPixels: CGFloat?) async -> PlatformImage? {
        guard let file = UIImage(contentsOfFile: url.path) else { return nil }
        if let maxPixels {
            return await file.byPreparingThumbnail(ofSize: CGSize(width: maxPixels, height: maxPixels))
        }
        return await file.byPreparingForDisplay()
    }
#else
    @concurrent
    nonisolated func decodedImage(_ url: URL, maxPixels: CGFloat?) async -> PlatformImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        var options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        if let maxPixels { options[kCGImageSourceThumbnailMaxPixelSize] = maxPixels }
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return NSImage(cgImage: image, size: .zero)
    }
#endif

#if os(iOS)
    /// UIKit background time for one sync job: asked for as it starts, given back as it ends or when the time runs
    /// out (`onExpiry` first: it cancels the job).
    @MainActor
    final class BackgroundTime {
        private var id = UIBackgroundTaskIdentifier.invalid

        init(_ name: String, onExpiry: @escaping () -> Void) {
            id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
                onExpiry()
                self?.end()
            }
        }

        func end() {
            guard id != .invalid else { return }
            UIApplication.shared.endBackgroundTask(id)
            id = .invalid
        }
    }
#else
    /// A Mac app isn't suspended, but App Nap would slow a sync in a hidden window: the job holds an activity until it
    /// ends. Never expires, so `onExpiry` is unused.
    @MainActor
    final class BackgroundTime {
        private var activity: (any NSObjectProtocol)?

        init(_ name: String, onExpiry: @escaping () -> Void) {
            activity = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep, reason: name)
        }

        func end() {
            activity.map(ProcessInfo.processInfo.endActivity)
            activity = nil
        }
    }
#endif
