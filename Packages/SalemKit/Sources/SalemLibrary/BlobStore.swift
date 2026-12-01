import CryptoKit
import Foundation

/// Audio files stored by content (plan D8): `<directory>/<sha256>.m4a`, one file per distinct original.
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

    /// Stores `file`, whose SHA-256 is `id`, and returns its blob and metadata. A FLAC is remuxed into MP4 and
    /// verified against its MD5 (plan D2); an M4A is cloned, which on APFS shares the original's disk blocks.
    /// Throws, leaving nothing behind, if the file can't be read, remuxed or verified.
    public func store(_ file: URL, id: String) async throws -> (blob: Blob, metadata: TrackMetadata) {
        let temporary = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: temporary) }

        let size = try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int ?? 0
        let metadata: TrackMetadata
        switch file.pathExtension.lowercased() {
        case "flac":
            let flac = try FLACRemuxer.remux(file, to: temporary)
            try await RemuxVerifier.verify(temporary, original: file, metadata: flac)
            metadata = TrackMetadata(flac: flac, fileSize: size)
        case "m4a":
            try FileManager.default.copyItem(at: file, to: temporary)
            metadata = try await TrackMetadata(m4a: temporary)
        default:
            throw CocoaError(.fileReadUnsupportedScheme, userInfo: [NSURLErrorKey: file])
        }

        let blob = Blob(id: id, size: Int64(size), fileExtension: "m4a")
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
