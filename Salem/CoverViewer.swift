import SwiftUI
import UniformTypeIdentifiers

/// A cover full screen at its stored size (at most 1,500 px, plan D16): pinch to zoom (up to 5×), drag to move it
/// while zoomed, double tap to zoom in or out, swipe down (not zoomed) or Close to leave, long press to copy or share.
struct CoverViewer: View {
    let url: URL?
    @Environment(\.dismiss) private var dismiss
    @State private var zoom: CGFloat = 1
    @State private var zoomAtStart: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var offsetAtStart: CGSize = .zero
    /// During a drag, whether it can close the viewer: it started not zoomed and no pinch joined it. Nil between drags.
    @State private var swipeCloses: Bool?

    var body: some View {
        GeometryReader { geometry in
            let side = min(geometry.size.width, geometry.size.height)
            Cover(url: url)
                .frame(width: side, height: side)
                .coverActions(url)
                .scaleEffect(zoom)
                .offset(offset)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(.rect)
                .gesture(
                    MagnifyGesture()
                        .onChanged {
                            swipeCloses = false  // a pinch back to 1× moves the fingers too: that's not a swipe
                            zoom = min(max(zoomAtStart * $0.magnification, 1), 5)
                        }
                        .onEnded { _ in
                            zoomAtStart = zoom
                            withAnimation(.snappy) { offset = clamped(offset, side: side) }
                            offsetAtStart = offset
                        }
                )
                .simultaneousGesture(
                    DragGesture()
                        .onChanged { drag in
                            if swipeCloses == nil { swipeCloses = zoom == 1 }
                            let moved = CGSize(
                                width: offsetAtStart.width + drag.translation.width,
                                height: offsetAtStart.height + drag.translation.height)
                            // Not zoomed, the cover follows the finger down, to be swiped away.
                            offset =
                                swipeCloses == true
                                ? CGSize(width: 0, height: max(moved.height, 0)) : clamped(moved, side: side)
                        }
                        .onEnded { drag in
                            defer { swipeCloses = nil }
                            if swipeCloses == true, zoom == 1, drag.translation.height > 120 { return dismiss() }
                            withAnimation(.snappy) { if zoom == 1 { offset = .zero } }
                            offsetAtStart = offset
                        }
                )
                .onTapGesture(count: 2) {
                    withAnimation(.snappy) {
                        zoom = zoom > 1 ? 1 : 2.5
                        offset = .zero
                    }
                    (zoomAtStart, offsetAtStart) = (zoom, .zero)
                }
        }
        .background(.black)
        .overlay(alignment: .topTrailing) {
            Button("Close", systemImage: "xmark") { dismiss() }
                .labelStyle(.iconOnly)
                .font(.title2)
                .foregroundStyle(.white)
                .buttonStyle(.glass)
                .padding()
        }
        .accessibilityElement(children: .contain)
        .accessibilityZoomAction { action in
            withAnimation { zoom = action.direction == .zoomIn ? min(zoom * 1.5, 5) : max(zoom / 1.5, 1) }
            (zoomAtStart, offset, offsetAtStart) = (zoom, .zero, .zero)
        }
    }

    /// `offset` kept within what the zoom adds on each side, so the cover never leaves a gap at an edge.
    private func clamped(_ offset: CGSize, side: CGFloat) -> CGSize {
        let limit = (zoom - 1) * side / 2
        return CGSize(
            width: min(max(offset.width, -limit), limit), height: min(max(offset.height, -limit), limit))
    }
}

extension View {
    /// Copy and Share on a long press, in the system's context menu, as Photos offers them: the stored cover (at most
    /// 1,500 px). The image is read only when copied; Share hands over the file. The preview is the cover alone: in a
    /// List row (a playlist's header) the menu would otherwise lift the whole row, title and buttons included.
    func coverActions(_ url: URL?) -> some View { coverActions(url) { EmptyView() } }

    /// Copy and Share, then `more` (Now Playing's choice of cover or visualizer).
    func coverActions(_ url: URL?, @ViewBuilder more: () -> some View) -> some View {
        contextMenu {
            more()
            if let url {
                Button("Copy", systemImage: "doc.on.doc") {
                    // The stored JPEG as is (D16), not decoded and encoded again.
                    if let data = try? Data(contentsOf: url) { Pasteboard.copy(data, as: .jpeg) }
                }
                ShareLink(item: url) { Label("Share…", systemImage: "square.and.arrow.up") }
            }
        } preview: {
            Cover(url: url).frame(width: 320, height: 320)
        }
    }

    /// Shows `url`'s cover full screen while `isPresented`; in a sheet on the Mac, which has no full-screen cover.
    func coverViewer(_ url: URL?, isPresented: Binding<Bool>) -> some View {
        #if os(iOS)
            fullScreenCover(isPresented: isPresented) { CoverViewer(url: url) }
        #else
            sheet(isPresented: isPresented) { CoverViewer(url: url).frame(minWidth: 600, minHeight: 600) }
        #endif
    }
}
