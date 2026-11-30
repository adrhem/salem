import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Covers as JPEG files, two per distinct image (plan D16): `<id>.jpg`, at most 1,500 px (Now Playing, the lock
/// screen), and `<id>-thumb.jpg`, at most 600 px (lists and grids). The id is the SHA-256 of the image as embedded,
/// so an album's tracks share one cover, converted once. The original isn't kept.
public struct ArtworkStore: Sendable {
    public let directory: URL

    static let largeSize = 1_500
    static let thumbnailSize = 600
    /// Bigger images are refused before decoding: 36 megapixels already decode to ~144 MB.
    static let maxPixels = 36_000_000
    static let accepted: [UTType] = [.jpeg, .png, .heic]

    public init(directory: URL) {
        self.directory = directory
    }

    /// Stores `image` unless it's already there, and returns its id. Nil when it isn't a JPEG, PNG or HEIC image
    /// or has more than `maxPixels`.
    public func store(_ image: Data) throws -> String? {
        let id = SHA256.hash(data: image).hex
        // The thumbnail is written last: when it's there, both are.
        if FileManager.default.fileExists(atPath: thumbnailURL(for: id).path) { return id }
        guard let source = CGImageSourceCreateWithData(image as CFData, nil),
            let type = CGImageSourceGetType(source).flatMap({ UTType($0 as String) }),
            Self.accepted.contains(where: type.conforms(to:)),
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? Int,
            let height = properties[kCGImagePropertyPixelHeight] as? Int,
            width * height <= Self.maxPixels,
            let large = Self.jpeg(source, maxSize: Self.largeSize),
            // From the large copy: decoding a 1,500 px JPEG again is cheaper than the original.
            let thumbnail = CGImageSourceCreateWithData(large as CFData, nil)
                .flatMap({ Self.jpeg($0, maxSize: Self.thumbnailSize) })
        else { return nil }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try large.write(to: url(for: id), options: .atomic)
        try thumbnail.write(to: thumbnailURL(for: id), options: .atomic)
        return id
    }

    /// The cover at most 1,500 px wide or high.
    public func url(for id: String) -> URL {
        directory.appending(path: Self.fileNames(of: id)[0])
    }

    /// The cover at most 600 px wide or high.
    public func thumbnailURL(for id: String) -> URL {
        directory.appending(path: Self.fileNames(of: id)[1])
    }

    /// The files a cover takes in `directory`, so a sweep knows what to keep.
    public static func fileNames(of id: String) -> [String] {
        ["\(id).jpg", "\(id)-thumb.jpg"]
    }

    /// The image scaled down to fit `maxSize` pixels (never up), turned upright by its orientation tag, as JPEG.
    /// Re-encoding even a small JPEG drops its metadata (EXIF can carry a location) and CMYK color.
    private static func jpeg(_ source: CGImageSource, maxSize: Int) -> Data? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxSize,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary).flatMap(jpeg)
    }

    static func jpeg(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(
            destination, image,
            [
                kCGImageDestinationLossyCompressionQuality: 0.85,
                // JPEG has no transparency: a transparent PNG would turn black.
                kCGImageDestinationBackgroundColor: CGColor(gray: 1, alpha: 1),
            ] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}
