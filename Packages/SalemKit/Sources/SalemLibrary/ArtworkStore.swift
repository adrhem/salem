import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Cover images as files, one per distinct image (plan D3): an album's tracks all share one file.
public struct ArtworkStore: Sendable {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    /// Stores `image` unless an identical one is already there, and returns its file name, "<sha256>.<ext>".
    /// Returns nil when ImageIO doesn't recognize the bytes as an image.
    public func store(_ image: Data) throws -> String? {
        guard let source = CGImageSourceCreateWithData(image as CFData, nil),
            let type = CGImageSourceGetType(source).flatMap({ UTType($0 as String) }),
            let fileExtension = type.preferredFilenameExtension
        else { return nil }
        let name = SHA256.hash(data: image).map { String(format: "%02x", $0) }.joined() + "." + fileExtension
        let url = url(for: name)
        if !FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try image.write(to: url, options: .atomic)
        }
        return name
    }

    public func url(for fileName: String) -> URL {
        directory.appending(path: fileName)
    }
}
