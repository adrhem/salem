import Foundation

/// The metadata of a FLAC file (plan D3): stream info, every Vorbis comment and the embedded pictures.
///
/// Format: RFC 9639. A file is `fLaC`, then metadata blocks, then audio frames from `audioOffset` on.
/// Only the blocks are read here; the frames are the muxer's business.
public struct FLACMetadata: Equatable, Sendable {
    public var streamInfo: StreamInfo
    /// Vorbis comments by uppercase key (the format's keys are case-insensitive), values in file order.
    /// The vendor string is not a tag and is left out.
    public var tags: [String: [String]]
    public var pictures: [Picture]
    /// Byte offset of the first audio frame.
    public var audioOffset: Int
    /// Where STREAMINFO's 34-byte body sits in the file: the muxer copies it into `dfLa`.
    var streamInfoBody = 0..<0

    public struct StreamInfo: Equatable, Sendable {
        /// Samples per frame (per channel). Every frame has `maxBlockSize` samples except possibly the last one.
        public var minBlockSize: Int
        public var maxBlockSize: Int
        /// Bytes; 0 means unknown.
        public var minFrameSize: Int
        public var maxFrameSize: Int
        public var sampleRate: Int
        public var channels: Int
        public var bitsPerSample: Int
        /// Samples per channel; 0 means the encoder didn't know.
        public var totalSamples: Int
        /// MD5 of the decoded audio; all zeros when the encoder didn't compute it.
        public var md5: Data

        public var duration: Double { Double(totalSamples) / Double(sampleRate) }
    }

    public struct Picture: Equatable, Sendable {
        /// ID3v2 APIC picture type: 3 is the front cover.
        public var type: Int
        public var mimeType: String
        public var description: String
        public var width: Int
        public var height: Int
        public var data: Data
    }
}

public enum FLACError: Error, Equatable {
    /// No `fLaC` marker at the start (after an optional ID3v2 tag).
    case notFLAC
    /// The file ends inside a metadata block.
    case truncated
    /// The first block is not a valid STREAMINFO.
    case invalidStreamInfo
    /// No valid frame starts at this byte offset, or the frame there fails its CRC.
    case invalidFrame(offset: Int)
    /// The frames add up to a different length than STREAMINFO declares.
    case sampleCountMismatch
    /// The remuxed file doesn't decode to the original audio.
    case audioMismatch
}

extension FLACError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .notFLAC: "Not a FLAC file."
        case .truncated, .invalidStreamInfo, .invalidFrame, .sampleCountMismatch: "The file is damaged."
        case .audioMismatch: "Couldn't be stored without changing the audio."
        }
    }
}

extension FLACMetadata {
    /// Reads the FLAC file at `url`. It is memory-mapped, so only the pages holding metadata are read from disk.
    public init(contentsOf url: URL) throws {
        try self.init(Data(contentsOf: url, options: .alwaysMapped))
    }

    public init(_ data: Data) throws {
        var reader = ByteReader(data)
        try reader.skipID3v2()
        guard reader.remaining >= 4, try reader.bytes(4).elementsEqual("fLaC".utf8) else { throw FLACError.notFLAC }

        var streamInfo: StreamInfo?
        var tags: [String: [String]] = [:]
        var pictures: [Picture] = []
        var streamInfoBody = 0..<0
        var isLast = false
        while !isLast {
            let header = try reader.uint(1)
            isLast = header & 0x80 != 0
            let length = Int(try reader.uint(3))
            let body = reader.offset..<reader.offset + length
            var block = ByteReader(try reader.bytes(length))
            switch header & 0x7F {
            case 0:
                // Always 34 bytes (RFC 9639). The muxer copies it into `dfLa` as is, so anything else is refused here.
                guard length == 34 else { throw FLACError.invalidStreamInfo }
                streamInfo = try? StreamInfo(&block)
                streamInfoBody = body
            // A malformed comment or picture block is skipped, not fatal: the audio still plays.
            case 4:
                if let comments = try? Self.vorbisComments(&block) { tags.merge(comments) { $0 + $1 } }
            case 6:
                if let picture = try? Picture(&block) { pictures.append(picture) }
            default:
                break  // padding, seek table, application, cue sheet
            }
        }
        guard let streamInfo, streamInfo.sampleRate > 0 else { throw FLACError.invalidStreamInfo }
        self.init(
            streamInfo: streamInfo, tags: tags, pictures: pictures, audioOffset: reader.offset,
            streamInfoBody: streamInfoBody)
    }

    /// Little-endian lengths, unlike the rest of FLAC: the block is a Vorbis comment header as Ogg Vorbis has it.
    private static func vorbisComments(_ block: inout ByteReader) throws -> [String: [String]] {
        _ = try block.bytes(try block.uint32LE())  // vendor string
        var tags: [String: [String]] = [:]
        for _ in 0..<(try block.uint32LE()) {
            let comment = String(decoding: try block.bytes(try block.uint32LE()), as: UTF8.self)
            guard let equals = comment.firstIndex(of: "=") else { continue }
            tags[comment[..<equals].uppercased(), default: []].append(String(comment[comment.index(after: equals)...]))
        }
        return tags
    }
}

extension FLACMetadata.StreamInfo {
    fileprivate init(_ block: inout ByteReader) throws {
        minBlockSize = Int(try block.uint(2))
        maxBlockSize = Int(try block.uint(2))
        minFrameSize = Int(try block.uint(3))
        maxFrameSize = Int(try block.uint(3))
        // 20 bits sample rate, 3 bits channels - 1, 5 bits bits per sample - 1, 36 bits total samples.
        let packed = try block.uint(8)
        sampleRate = Int(packed >> 44)
        channels = Int(packed >> 41 & 0x7) + 1
        bitsPerSample = Int(packed >> 36 & 0x1F) + 1
        totalSamples = Int(packed & 0xF_FFFF_FFFF)
        md5 = Data(try block.bytes(16))
    }
}

extension FLACMetadata.Picture {
    fileprivate init(_ block: inout ByteReader) throws {
        type = Int(try block.uint(4))
        mimeType = String(decoding: try block.bytes(Int(try block.uint(4))), as: UTF8.self)
        description = String(decoding: try block.bytes(Int(try block.uint(4))), as: UTF8.self)
        width = Int(try block.uint(4))
        height = Int(try block.uint(4))
        _ = try block.bytes(8)  // color depth, palette size
        // A copy, so the picture doesn't keep the whole memory-mapped file alive.
        data = Data(try block.bytes(Int(try block.uint(4))))
    }
}

/// Sequential reads over `Data` that throw `FLACError.truncated` instead of crashing past the end.
struct ByteReader {
    private let data: Data
    private(set) var offset = 0

    init(_ data: Data) {
        self.data = data
    }

    var remaining: Int { data.count - offset }

    /// The next `count` bytes, as a slice that shares the file's memory.
    mutating func bytes(_ count: Int) throws -> Data {
        guard count >= 0, count <= remaining else { throw FLACError.truncated }
        // A Data slice keeps its parent's indices, so positions are relative to startIndex, not 0.
        let start = data.startIndex + offset
        offset += count
        return data[start..<start + count]
    }

    /// An unsigned big-endian integer of `count` bytes (at most 8).
    mutating func uint(_ count: Int) throws -> UInt64 {
        try bytes(count).reduce(0) { $0 << 8 | UInt64($1) }
    }

    mutating func uint32LE() throws -> Int {
        Int(try bytes(4).reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) })
    }

    /// Skips an ID3v2 tag, which some taggers put before `fLaC` although the format doesn't allow it.
    mutating func skipID3v2() throws {
        guard remaining >= 10, data[data.startIndex..<data.startIndex + 3].elementsEqual("ID3".utf8) else { return }
        let header = try bytes(10)
        let hasFooter = header[header.startIndex + 5] & 0x10 != 0
        // The size is "syncsafe": 4 bytes of 7 bits each.
        let size = header.suffix(4).reduce(0) { $0 << 7 | Int($1 & 0x7F) }
        _ = try bytes(size + (hasFooter ? 10 : 0))
    }
}
