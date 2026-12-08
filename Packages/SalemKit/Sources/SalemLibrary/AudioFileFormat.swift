import AVFoundation

/// An audio file format Salem imports (plan D26): how its tags are read and how it's stored. Adding one is a type, a
/// line in `audioFileFormats`, its fixtures and its tests.
protocol AudioFileFormat: SendableMetatype {
    /// Lowercased.
    static var extensions: Set<String> { get }
    /// The extension of the file the player plays.
    static var storedExtension: String { get }
    /// Tags, cover and format from ranges of the file, without its audio (plan D25). `read` returns the bytes of a
    /// range within `size`; `prefix` bytes are read first.
    static func metadata(
        size: Int64, prefix: Int64, read: (Range<Int64>) async throws -> Data
    ) async throws -> TrackMetadata
    /// Writes the file the player plays at `destination` (a clone, a remux...), verified, and returns its metadata.
    /// Throws if `original` can't be read, stored or verified.
    static func store(_ original: URL, at destination: URL) async throws -> TrackMetadata
}

let audioFileFormats: [any AudioFileFormat.Type] = [
    FLACFile.self, M4AFile.self, WAVFile.self, AIFFFile.self, MP3File.self,
]

extension AudioFileFormat {
    /// Clones `original` to `destination` (on APFS the clone shares its disk blocks) and reads it, the whole file at
    /// hand. Throws if AVFoundation finds no audio in it, as it would at play time.
    static func storeAsIs(_ original: URL, at destination: URL) async throws -> TrackMetadata {
        try FileManager.default.copyItem(at: original, to: destination)
        let file = try Data(contentsOf: destination, options: .alwaysMapped)
        let metadata = try await metadata(size: Int64(file.count), prefix: 65_536) {
            file.subdata(in: Int($0.lowerBound)..<Int($0.upperBound))
        }
        guard try await !AVURLAsset(url: destination).loadTracks(withMediaType: .audio).isEmpty else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSURLErrorKey: original])
        }
        return metadata
    }
}

/// File extensions Salem imports, lowercased: from Documents and from a server alike. Anything else is ignored.
public let audioFileExtensions = Set(audioFileFormats.flatMap { $0.extensions })

/// The format of files with this extension, in any case; nil if Salem doesn't import them.
func audioFileFormat(_ fileExtension: String) -> (any AudioFileFormat.Type)? {
    audioFileFormats.first { $0.extensions.contains(fileExtension.lowercased()) }
}
