import Foundation

/// FLAC: stored remuxed into MP4 and verified against its MD5 (plan D2); tags from its own metadata blocks (plan D3).
enum FLACFile: AudioFileFormat {
    static let extensions: Set<String> = ["flac"]
    static let storedExtension = "m4a"

    static func store(_ original: URL, at destination: URL) async throws -> TrackMetadata {
        let flac = try FLACRemuxer.remux(original, to: destination)
        try await RemuxVerifier.verify(destination, original: original, metadata: flac)
        let size = try FileManager.default.attributesOfItem(atPath: original.path)[.size] as? Int
        return TrackMetadata(flac: flac, fileSize: size)
    }

    /// The metadata blocks come first: the start is read, twice as much each time, until they end.
    static func metadata(
        size: Int64, prefix: Int64, read: (Range<Int64>) async throws -> Data
    ) async throws -> TrackMetadata {
        var start = Data(try await read(0..<min(prefix, size)))
        while true {
            do {
                return TrackMetadata(flac: try FLACMetadata(start), fileSize: Int(size))
            } catch FLACError.truncated where start.count < size {
                let end = Int64(start.count)
                start += try await read(end..<min(end * 2, size))
            }
        }
    }
}

extension TrackMetadata {
    /// From a FLAC file's own metadata. The cover is the front-cover picture, or else the first one. With the file's
    /// size, the bitrate: the bytes after the metadata over the length.
    public init(flac: FLACMetadata, fileSize: Int? = nil) {
        let front = flac.pictures.first { $0.type == 3 } ?? flac.pictures.first
        let info = flac.streamInfo
        self.init(
            duration: info.duration, tags: flac.tags, cover: front?.data,
            format: AudioFormat(
                codec: "FLAC", sampleRate: info.sampleRate, bitDepth: info.bitsPerSample, channels: info.channels,
                bitrate: fileSize.flatMap {
                    info.duration > 0 ? Int(Double($0 - flac.audioOffset) * 8 / info.duration) : nil
                },
                remuxed: true))
    }
}
