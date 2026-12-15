// `make icons`: draws Art/Icons/*.svg into an asset catalog under build/ (plan D36), compiled with
// Salem/AppIconStyle.swift. Usage: appicons <folder of SVGs> <catalog to write>.
//
// - `<art>-<background>.appiconset`: every icon but the app's own (`AppIcon.icon`), the iPhone's and iPad's
//   alternate icons; flat 1024 px PNGs, a fraction of an `.icon`'s size each.
// - `IconArt/<art>.imageset`: each drawing alone, transparent, for Appearance's previews and the Mac's Dock.
import AppKit
import UniformTypeIdentifiers

@main
struct AppIcons {
    static func main() throws {
        let arguments = CommandLine.arguments
        guard arguments.count == 3 else {
            FileHandle.standardError.write(Data("Usage: appicons <svg folder> <catalog>\n".utf8))
            exit(2)
        }
        let (svgs, catalog) = (URL(filePath: arguments[1]), URL(filePath: arguments[2]))
        try? FileManager.default.removeItem(at: catalog)
        try write(["info": info], to: catalog)
        try write(["info": info, "properties": ["provides-namespace": true]], to: catalog.appending(path: "IconArt"))
        for art in IconArt.allCases {
            let url = svgs.appending(path: "\(art.rawValue).svg")
            guard let drawing = NSImage(contentsOf: url) else { throw Failure("Can't read \(url.path)") }
            let set = catalog.appending(path: "IconArt/\(art.rawValue).imageset")
            try write(["info": info, "images": [["idiom": "universal", "filename": "art.png"]]], to: set)
            try png(drawing, side: 512, background: nil, to: set.appending(path: "art.png"))
            for background in IconBackground.allCases {
                guard let name = IconChoice(art: art, background: background).alternateName else { continue }
                let set = catalog.appending(path: "\(name).appiconset")
                let image: [String: Any] = [
                    "idiom": "universal", "platform": "ios", "size": "1024x1024", "filename": "icon.png",
                ]
                try write(["info": info, "images": [image]], to: set)
                try png(drawing, side: 1024, background: background, to: set.appending(path: "icon.png"))
            }
        }
    }

    static let info = ["author": "xcode", "version": 1] as [String: Any]

    /// `drawing` on a `side` px square: on `background`'s gradient at the icon's scale, opaque; else alone, edge to
    /// edge, transparent.
    static func png(_ drawing: NSImage, side: Int, background: IconBackground?, to url: URL) throws {
        let alpha: CGImageAlphaInfo = background == nil ? .premultipliedLast : .noneSkipLast
        guard
            let context = CGContext(
                data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: alpha.rawValue)
        else { throw Failure("Can't draw \(url.lastPathComponent)") }
        let full = CGRect(x: 0, y: 0, width: side, height: side)
        var rect = full
        if let background {
            let (top, bottom) = background.gradient
            let colors = [bottom, top].map { CGColor(srgbRed: $0.red, green: $0.green, blue: $0.blue, alpha: 1) }
            let gradient = CGGradient(colorsSpace: nil, colors: colors as CFArray, locations: [0, 1])!
            context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: side), options: [])
            rect = full.insetBy(
                dx: full.width * (1 - IconChoice.artScale) / 2, dy: full.height * (1 - IconChoice.artScale) / 2)
        }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        drawing.draw(in: rect)
        NSGraphicsContext.current = nil
        guard let image = context.makeImage(),
            let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { throw Failure("Can't write \(url.path)") }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw Failure("Can't write \(url.path)") }
    }

    /// `contents` as the `Contents.json` of `folder`, which is created first: the images go in it.
    static func write(_ contents: [String: Any], to folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: contents, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: folder.appending(path: "Contents.json"))
    }

    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }
}
