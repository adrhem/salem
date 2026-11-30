import Foundation

/// Rewrites a FLAC file as FLAC-in-MP4 (plan D2), following "Encapsulation of FLAC in ISO Base Media File Format".
///
/// Lossless by construction: the frames are copied byte for byte, and only the container changes. MP4's sample
/// table gives AVFoundation the size and duration of every frame, so seeking is sample-exact and the last,
/// shorter frame keeps its real length (gapless).
public enum FLACRemuxer {
    /// Writes `source` as FLAC-in-MP4 at `destination`, replacing any file there, and returns the source's
    /// metadata, with `totalSamples` counted from the frames: STREAMINFO may leave it 0 (unknown), and when it
    /// doesn't, the frames must add up to it. Throws without leaving a file behind if any frame fails its checks.
    @discardableResult
    public static func remux(_ source: URL, to destination: URL) throws -> FLACMetadata {
        let data = try Data(contentsOf: source, options: .alwaysMapped)
        var metadata = try FLACMetadata(data)
        let frames = try metadata.frames(in: data)
        metadata.streamInfo.totalSamples = frames.reduce(0) { $0 + $1.samples }
        guard let first = frames.first, let last = frames.last else { throw FLACError.invalidFrame(offset: 0) }
        let audio = data[data.startIndex + first.offset..<data.startIndex + last.offset + last.size]
        let header = header(metadata, data: data, frames: frames)

        try Data().write(to: destination)
        do {
            let file = try FileHandle(forWritingTo: destination)
            defer { try? file.close() }
            try file.write(contentsOf: header)
            try file.write(contentsOf: audio)
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
        return metadata
    }

    /// Everything before the audio: `ftyp`, `moov`, and `mdat`'s own header.
    static func header(_ metadata: FLACMetadata, data: Data, frames: [FLACFrame]) -> Data {
        let audioSize = frames.reduce(0) { $0 + $1.size }
        let ftyp = box("ftyp", Data("M4A ".utf8), uint32(0), Data("M4A mp42isom".utf8))
        // `mdat` needs a 64-bit size past 4 GiB; its header is 8 or 16 bytes.
        let mdatHeader =
            audioSize + 8 > UInt32.max
            ? uint32(1) + Data("mdat".utf8) + uint64(audioSize + 16) : uint32(audioSize + 8) + Data("mdat".utf8)
        // The chunk offset is written inside `moov`, so measure `moov` first: its size doesn't depend on the value.
        let moovSize = moov(metadata, data: data, frames: frames, audioOffset: 0).count
        let audioOffset = ftyp.count + moovSize + mdatHeader.count
        return ftyp + moov(metadata, data: data, frames: frames, audioOffset: audioOffset) + mdatHeader
    }

    private static func moov(_ metadata: FLACMetadata, data: Data, frames: [FLACFrame], audioOffset: Int) -> Data {
        let info = metadata.streamInfo
        let duration = frames.reduce(0) { $0 + $1.samples }
        // Version 1 boxes carry 64-bit times; needed past 2^32 samples (6.2 hours at 192 kHz).
        let long = duration > UInt32.max
        let times = long ? uint64(0) + uint64(0) : uint32(0) + uint32(0)  // creation and modification: unset
        let timeScaleAndDuration = uint32(info.sampleRate) + (long ? uint64(duration) : uint32(duration))
        let version: UInt8 = long ? 1 : 0
        let matrix = [0x1_0000, 0, 0, 0, 0x1_0000, 0, 0, 0, 0x4000_0000].reduce(into: Data()) { $0 += uint32($1) }

        let mvhd = fullBox(
            "mvhd", version: version, times, timeScaleAndDuration, uint32(0x1_0000), uint16(0x100), Data(count: 10),
            matrix, Data(count: 24), uint32(2))
        let tkhd = fullBox(
            "tkhd", version: version, flags: 0x3, times, uint32(1), uint32(0),
            long ? uint64(duration) : uint32(duration), Data(count: 8), uint16(0), uint16(0), uint16(0x100),
            uint16(0), matrix, uint32(0), uint32(0))
        let mdhd = fullBox("mdhd", version: version, times, timeScaleAndDuration, uint16(0x55C4), uint16(0))  // "und"
        let hdlr = fullBox("hdlr", uint32(0), Data("soun".utf8), Data(count: 12), Data("SoundHandler\0".utf8))
        let dinf = box("dinf", fullBox("dref", uint32(1), fullBox("url ", flags: 1)))

        let sampleEntry = box(
            "fLaC", Data(count: 6), uint16(1), Data(count: 8), uint16(info.channels), uint16(info.bitsPerSample),
            uint16(0), uint16(0), uint32(sampleRateField(info.sampleRate) << 16), dfLa(metadata, data: data))
        let stsd = fullBox("stsd", uint32(1), sampleEntry)
        // Run-length coded durations: every frame but the last usually has the same length.
        var runs: [(count: Int, samples: Int)] = []
        for frame in frames {
            if runs.last?.samples == frame.samples {
                runs[runs.count - 1].count += 1
            } else {
                runs.append((1, frame.samples))
            }
        }
        let stts = fullBox(
            "stts", uint32(runs.count), runs.reduce(into: Data()) { $0 += uint32($1.count) + uint32($1.samples) })
        let stsc = fullBox("stsc", uint32(1), uint32(1), uint32(frames.count), uint32(1))  // one chunk, every frame
        let stsz = fullBox(
            "stsz", uint32(0), uint32(frames.count), frames.reduce(into: Data()) { $0 += uint32($1.size) })
        // No `stss`: every FLAC frame is a sync sample, and the spec says the box shall not be present.
        // One chunk, right after the header (a few KB), so a 32-bit offset always fits; no `co64`.
        let stco = fullBox("stco", uint32(1), uint32(audioOffset))
        let stbl = box("stbl", stsd, stts, stsc, stsz, stco)

        let minf = box("minf", fullBox("smhd", uint32(0)), dinf, stbl)
        return box("moov", mvhd, box("trak", tkhd, box("mdia", mdhd, hdlr, minf)))
    }

    /// STREAMINFO alone, flagged as the last block. The spec asks to keep all the native metadata, but Apple's
    /// FLAC decoder refuses a `dfLa` box over 256 bytes (measured: 256 decodes, 257 fails), which real tags and
    /// any picture exceed. Tags live in the database and covers in the artwork cache instead. ffmpeg does the same.
    private static func dfLa(_ metadata: FLACMetadata, data: Data) -> Data {
        let body = data[
            data.startIndex + metadata.streamInfoBody.lowerBound..<data.startIndex + metadata.streamInfoBody.upperBound]
        return fullBox("dfLa", Data([0x80, 0, 0, UInt8(body.count)]) + body)
    }

    /// The sample entry's 16-bit rate field. Above 65,535 Hz the spec asks for the greatest regular division
    /// (96 and 192 kHz → 48,000), or 65,535 if there is none; the real rate is in STREAMINFO.
    static func sampleRateField(_ rate: Int) -> Int {
        var field = rate
        while field > 0xFFFF, field.isMultiple(of: 2) { field /= 2 }
        return min(field, 0xFFFF)
    }

    // MARK: - Box writing (ISO/IEC 14496-12): a 32-bit big-endian size, a four-letter type, the content.

    private static func box(_ type: String, _ content: Data...) -> Data {
        let body = content.reduce(into: Data()) { $0 += $1 }
        return uint32(8 + body.count) + Data(type.utf8) + body
    }

    /// A box that starts with a version byte and 24 bits of flags.
    private static func fullBox(_ type: String, version: UInt8 = 0, flags: Int = 0, _ content: Data...) -> Data {
        let versionAndFlags = Data([version, UInt8(flags >> 16 & 0xFF), UInt8(flags >> 8 & 0xFF), UInt8(flags & 0xFF)])
        return box(type, content.reduce(into: versionAndFlags) { $0 += $1 })
    }

    private static func uint16(_ value: Int) -> Data { bigEndian(UInt16(value)) }
    private static func uint32(_ value: Int) -> Data { bigEndian(UInt32(value)) }
    private static func uint64(_ value: Int) -> Data { bigEndian(UInt64(value)) }

    private static func bigEndian(_ value: some FixedWidthInteger) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }
}
