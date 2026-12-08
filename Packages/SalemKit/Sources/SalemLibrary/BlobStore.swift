import CryptoKit
import Foundation

/// Audio files stored by content (plan D8): `<directory>/<sha256>.<extension>`, one file per distinct original.
///
/// The SHA-256 is always the original's, so a FLAC stored remuxed keeps the identity of the file it came from.
public struct BlobStore: Sendable {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public func url(for blob: Blob) -> URL {
        directory.appending(path: "\(blob.id).\(blob.fileExtension)")
    }

    /// The SHA-256 of a file, lowercase hex. The file is memory-mapped, so it's never all in memory at once.
    public static func sha256(of url: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: url, options: .alwaysMapped)).hex
    }

    /// Stores `file`, whose SHA-256 is `id`, the way its format stores it (plan D26), and returns its blob and
    /// metadata. Throws, leaving nothing behind, if the file can't be read, stored or verified.
    public func store(_ file: URL, id: String) async throws -> (blob: Blob, metadata: TrackMetadata) {
        guard let format = audioFileFormat(file.pathExtension) else {
            throw CocoaError(.fileReadUnsupportedScheme, userInfo: [NSURLErrorKey: file])
        }
        let temporary = FileManager.default.temporaryDirectory.appending(
            path: "\(UUID().uuidString).\(format.storedExtension)")
        defer { try? FileManager.default.removeItem(at: temporary) }

        let size = try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int ?? 0
        let metadata = try await format.store(file, at: temporary)

        let blob = Blob(id: id, size: Int64(size), fileExtension: format.storedExtension)
        let destination = url(for: blob)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // A file already there is the same original, stored and verified: by an import of the same content running
        // in parallel, or before a crash ahead of the database commit. Files only get there by an atomic move after
        // verification, so it's whole; keeping it means a file being played is never replaced.
        if !FileManager.default.fileExists(atPath: destination.path) {
            do {
                try FileManager.default.moveItem(at: temporary, to: destination)
            } catch CocoaError.fileWriteFileExists {}  // the parallel import got there between the check and the move
        }
        return (blob, metadata)
    }
}

extension Sequence<UInt8> {
    /// Lowercase hex, two digits per byte.
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}
