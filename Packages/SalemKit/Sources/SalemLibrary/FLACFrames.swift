import Foundation

/// One FLAC audio frame: an MP4 sample once remuxed (plan D2).
struct FLACFrame: Equatable, Sendable {
    /// Byte offset in the file.
    var offset: Int
    var size: Int
    /// Samples per channel: the frame's duration in the sample rate's units.
    var samples: Int
}

extension FLACMetadata {
    /// Every audio frame of `data`, the same file this metadata was read from.
    ///
    /// A frame doesn't store its length: it ends where the next one starts. Bytes that look like a frame start
    /// also occur inside compressed audio, so a boundary counts only when the frame before it passes its CRC-16
    /// and the header after it is valid (sync code, CRC-8, fields matching STREAMINFO, the expected frame or
    /// sample number). The last frame ends at the end of the file, or before a trailing ID3v1 or APEv2 tag.
    ///
    /// The input is untrusted, so the walk is bounded: a frame can't be larger than twice its audio stored
    /// uncompressed, only the last frame may be shorter than 16 samples (RFC 9639), and a file can't have more than
    /// `maxFrames` frames. A crafted file fails fast instead of exhausting memory.
    func frames(in data: Data) throws -> [FLACFrame] {
        try data.withUnsafeBytes { bytes in
            let end = FLACMetadata.audioEnd(bytes, from: audioOffset)
            guard let base = bytes.baseAddress else { throw FLACError.invalidFrame(offset: audioOffset) }
            var frames: [FLACFrame] = []
            var samples = 0
            var offset = audioOffset
            guard var header = FrameHeader(bytes, at: offset, end: end), header.matches(streamInfo),
                header.number == 0
            else { throw FLACError.invalidFrame(offset: offset) }

            while true {
                let expectedNumber = header.isVariable ? samples + header.samples : frames.count + 1
                // Uncompressed (verbatim) audio is the worst an encoder needs; side channels take one more bit.
                let maxSize = 2 * (header.samples * header.channels * (streamInfo.bitsPerSample + 1) + 7) / 8 + 64
                var crc = CRC16()
                var position = offset
                var next: FrameHeader?
                // Past the size limit by one byte: reaching it fails the frame.
                let limit = min(end, offset + maxSize + 1)
                while position < end {
                    // A frame can only start on a 0xFF byte: the CRC runs in one go up to the next one, which memchr
                    // finds with vector instructions. Compressed audio has one about every 256 bytes.
                    var stop = limit
                    if position + 1 < limit, let found = memchr(base + position + 1, 0xFF, limit - position - 1) {
                        stop = base.distance(to: UnsafeRawPointer(found))
                    }
                    crc.update(UnsafeRawBufferPointer(rebasing: bytes[position..<stop]))
                    position = stop
                    guard position - offset <= maxSize else { throw FLACError.invalidFrame(offset: offset) }
                    // Cheap tests first: a candidate needs a zero CRC and a sync byte.
                    guard crc.value == 0, position == end || bytes[position] == 0xFF else { continue }
                    if position == end { break }
                    if let candidate = FrameHeader(bytes, at: position, end: end), candidate.matches(streamInfo),
                        candidate.isVariable == header.isVariable, candidate.number == expectedNumber
                    {
                        next = candidate
                        break
                    }
                }
                guard crc.value == 0, next != nil || position == end, next == nil || header.samples >= 16,
                    frames.count < Self.maxFrames
                else {
                    throw FLACError.invalidFrame(offset: offset)
                }
                frames.append(FLACFrame(offset: offset, size: position - offset, samples: header.samples))
                samples += header.samples
                guard let next else { break }
                (header, offset) = (next, position)
            }
            // 0 means the encoder didn't know the length.
            guard streamInfo.totalSamples == 0 || samples == streamInfo.totalSamples else {
                throw FLACError.sampleCountMismatch
            }
            return frames
        }
    }

    /// About 53 hours at 44.1 kHz, or 12 hours at 192 kHz, with the usual 4,096-sample frames.
    static let maxFrames = 2_000_000

    /// Where the audio ends: the file's end, minus a trailing ID3v1 tag and then an APEv2 tag.
    private static func audioEnd(_ bytes: UnsafeRawBufferPointer, from start: Int) -> Int {
        var end = bytes.count
        if end - 128 >= start, bytes[end - 128..<end - 125].elementsEqual("TAG".utf8) {
            end -= 128
        }
        if end - 32 >= start, bytes[end - 32..<end - 24].elementsEqual("APETAGEX".utf8) {
            let footer = end - 32
            let size = (12..<16).reversed().reduce(0) { $0 << 8 | Int(bytes[footer + $1]) }
            let hasHeader = bytes[footer + 23] & 0x80 != 0
            end -= size + (hasHeader ? 32 : 0)
        }
        return max(end, start)
    }
}

/// The fields of a frame header (RFC 9639, section 9.1) that the muxer needs.
private struct FrameHeader {
    /// Variable block size: `number` counts samples, not frames.
    var isVariable: Bool
    var number: Int
    var samples: Int
    /// nil when the header defers to STREAMINFO.
    var sampleRate: Int?
    var channels: Int
    var bitsPerSample: Int?

    /// Parses the header at `offset`, or nil if it isn't a valid one (including a CRC-8 mismatch).
    init?(_ bytes: UnsafeRawBufferPointer, at offset: Int, end: Int) {
        var position = offset
        func next() -> Int? {
            guard position < end else { return nil }
            defer { position += 1 }
            return Int(bytes[position])
        }
        // 14-bit sync code, a reserved 0 bit, then the blocking strategy bit.
        guard next() == 0xFF, let b1 = next(), b1 & 0xFE == 0xF8, let b2 = next(), let b3 = next() else { return nil }
        isVariable = b1 & 1 == 1
        let blockSizeCode = b2 >> 4
        let sampleRateCode = b2 & 0xF
        let channelCode = b3 >> 4
        let sampleSizeCode = b3 >> 1 & 0x7
        guard blockSizeCode != 0, sampleRateCode != 0xF, channelCode <= 10, sampleSizeCode != 3, b3 & 1 == 0 else {
            return nil
        }

        // The frame or sample number, coded like UTF-8 (up to 7 bytes, up to 36 bits).
        // The first byte's leading 1 bits give the length: 0xxxxxxx is 1 byte, 110xxxxx 2 bytes, ... 11111110 7.
        guard let first = next() else { return nil }
        let leadingOnes = (~UInt8(first)).leadingZeroBitCount
        guard leadingOnes != 1, leadingOnes != 8 else { return nil }
        var number = first & (0x7F >> leadingOnes)
        for _ in 0..<max(leadingOnes - 1, 0) {
            guard let byte = next(), byte & 0xC0 == 0x80 else { return nil }
            number = number << 6 | byte & 0x3F
        }
        self.number = number

        switch blockSizeCode {
        case 1: samples = 192
        case 2...5: samples = 576 << (blockSizeCode - 2)
        case 6:
            guard let n = next() else { return nil }
            samples = n + 1
        case 7:
            guard let hi = next(), let lo = next() else { return nil }
            samples = (hi << 8 | lo) + 1
        default: samples = 256 << (blockSizeCode - 8)
        }

        let rates = [0, 88_200, 176_400, 192_000, 8_000, 16_000, 22_050, 24_000, 32_000, 44_100, 48_000, 96_000]
        switch sampleRateCode {
        case 0: sampleRate = nil
        case 12:
            guard let n = next() else { return nil }
            sampleRate = n * 1_000
        case 13:
            guard let hi = next(), let lo = next() else { return nil }
            sampleRate = hi << 8 | lo
        case 14:
            guard let hi = next(), let lo = next() else { return nil }
            sampleRate = (hi << 8 | lo) * 10
        default: sampleRate = rates[sampleRateCode]
        }
        // 0-7: that many channels minus one; 8-10: stereo coded as left/side, side/right or mid/side.
        channels = channelCode < 8 ? channelCode + 1 : 2
        bitsPerSample = [nil, 8, 12, nil, 16, 20, 24, 32][sampleSizeCode]

        var crc: UInt8 = 0
        for i in offset..<position {
            crc = CRC8.table[Int(crc ^ bytes[i])]
        }
        guard let stored = next(), stored == Int(crc) else { return nil }
    }

    /// The format requires every frame to agree with STREAMINFO.
    func matches(_ info: FLACMetadata.StreamInfo) -> Bool {
        channels == info.channels && (sampleRate ?? info.sampleRate) == info.sampleRate
            && (bitsPerSample ?? info.bitsPerSample) == info.bitsPerSample && samples <= info.maxBlockSize
    }
}

/// CRC-8 of frame headers: polynomial x^8 + x^2 + x + 1, initial value 0.
private enum CRC8 {
    static let table: [UInt8] = (0...255).map { byte in
        (0..<8).reduce(UInt8(byte)) { crc, _ in crc & 0x80 != 0 ? crc << 1 ^ 0x07 : crc << 1 }
    }
}

/// CRC-16 of whole frames: polynomial x^16 + x^15 + x^2 + 1, initial value 0. A frame's last two bytes are its
/// CRC, so the CRC over the whole frame, footer included, is 0.
///
/// Slicing-by-8: eight bytes per step through eight tables, instead of one byte per step through one. The CRC is
/// linear, so a byte's effect after k more bytes is a table of its own (`tables[k * 256 + byte]`), and the eight
/// lookups don't wait on each other.
struct CRC16 {
    static let tables: [UInt16] = {
        var tables = (0...255).map { byte in
            (0..<8).reduce(UInt16(byte) << 8) { crc, _ in crc & 0x8000 != 0 ? crc << 1 ^ 0x8005 : crc << 1 }
        }
        for k in 1..<8 {
            for byte in 0..<256 {
                let previous = tables[(k - 1) * 256 + byte]  // one more zero byte through the CRC
                tables.append(previous << 8 ^ tables[Int(previous >> 8)])
            }
        }
        return tables
    }()

    private(set) var value: UInt16 = 0

    mutating func update(_ bytes: UnsafeRawBufferPointer) {
        var crc = value
        Self.tables.withUnsafeBufferPointer { t in
            var i = 0
            while i + 8 <= bytes.count {
                // Only the first two bytes meet the CRC so far; the other six go in alone.
                let first =
                    t[7 * 256 + Int(UInt8(crc >> 8) ^ bytes[i])] ^ t[6 * 256 + Int(UInt8(crc & 0xFF) ^ bytes[i + 1])]
                    ^ t[5 * 256 + Int(bytes[i + 2])] ^ t[4 * 256 + Int(bytes[i + 3])]
                let second =
                    t[3 * 256 + Int(bytes[i + 4])] ^ t[2 * 256 + Int(bytes[i + 5])] ^ t[256 + Int(bytes[i + 6])]
                    ^ t[Int(bytes[i + 7])]
                crc = first ^ second
                i += 8
            }
            while i < bytes.count {
                crc = crc << 8 ^ t[Int(UInt8(crc >> 8) ^ bytes[i])]
                i += 1
            }
        }
        value = crc
    }
}
