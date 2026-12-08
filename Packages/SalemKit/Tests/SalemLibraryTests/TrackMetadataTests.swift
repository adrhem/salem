import Foundation
import Testing

@testable import SalemLibrary

struct TrackMetadataTests {
    @Test func fromFLAC() throws {
        let flac = try FLACMetadata(contentsOf: fixture("tagged", "flac"))
        let metadata = TrackMetadata(flac: flac)
        #expect(metadata.duration == 0.1)
        #expect(metadata.tags == flac.tags)
        #expect(metadata.cover == flac.pictures.first?.data)
    }

    @Test func fromM4AMapsITunesAtomsToVorbisNames() async throws {
        let metadata = try await TrackMetadata(m4a: fixture("tagged", "m4a"))
        #expect(
            metadata.tags == [
                "TITLE": ["Tíme ✓"], "ARTIST": ["One"], "ALBUMARTIST": ["Various"], "ALBUM": ["Fixtures"],
                "TRACKNUMBER": ["4"], "TRACKTOTAL": ["10"], "DISCNUMBER": ["1"], "DISCTOTAL": ["2"],
                "DATE": ["1973"], "GENRE": ["Rock"],
            ])
        #expect(metadata.duration == 0.1)
        #expect(metadata.cover?.starts(with: [0x89, 0x50, 0x4E, 0x47]) == true)  // PNG
    }

    @Test func theFormatComesFromTheStreamInfoOrTheMP4Track() async throws {
        let url = try fixture("stereo24", "flac")
        let metadata = try FLACMetadata(contentsOf: url)
        let size = try #require(try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int)
        let flac = try #require(TrackMetadata(flac: metadata, fileSize: size).format)
        #expect(flac.codec == "FLAC" && flac.sampleRate == 96_000 && flac.bitDepth == 24 && flac.channels == 2)
        #expect(flac.remuxed && flac.isLossless)
        #expect(flac.bitrate == Int(Double(size - metadata.audioOffset) * 8 / metadata.streamInfo.duration))
        let alac = try #require(try await TrackMetadata(m4a: fixture("tagged", "m4a")).format)
        #expect(alac.codec == "ALAC" && alac.sampleRate == 44_100 && alac.bitDepth == 16 && alac.channels == 1)
        #expect(!alac.remuxed && (alac.bitrate ?? 0) > 0)
    }

    @Test func fromM4AKeepsFreeformAtoms() async throws {
        // What rsgain writes for ReplayGain (plan D12).
        let m4a = try addingFreeformAtom(
            to: Data(contentsOf: fixture("tagged", "m4a")), name: "replaygain_track_gain", value: "-7.20 dB")
        let url = try temporaryDirectory().appending(path: "freeform.m4a")
        try m4a.write(to: url)
        #expect(try await TrackMetadata(m4a: url).tags["REPLAYGAIN_TRACK_GAIN"] == ["-7.20 dB"])
    }

    @Test func trackColumnsComeFromTheTags() {
        let metadata = TrackMetadata(
            duration: 413.5,
            tags: [
                "TITLE": ["Time"], "ARTIST": ["One", "Two"], "ALBUM": ["Album"], "TRACKNUMBER": ["4/10"],
                "DISCNUMBER": ["1"], "YEAR": ["1973"],
            ])
        let track = Track(blobID: "aa", metadata: metadata, artworkID: "cover.jpg")
        #expect(track.title == "Time" && track.artist == "One, Two" && track.album == "Album")
        #expect(track.trackNumber == 4 && track.discNumber == 1 && track.year == 1973)
        #expect(track.albumArtist == nil && track.duration == 413.5 && track.artworkID == "cover.jpg")
        #expect(
            Track(blobID: "aa", metadata: TrackMetadata(duration: 1, tags: ["DATE": ["1973-03-01"]]), artworkID: nil)
                .year == 1973)
    }

    /// From ranges of the file (plan D25), the same as from the whole file. A FLAC's start grows until its metadata
    /// ends; an M4A with its `moov` after the audio (as the fixture's) reads the boxes' headers and the `moov`, not
    /// the audio.
    @Test func fromRangesOfTheFile() async throws {
        for (name, fileExtension) in [("tagged", "flac"), ("stereo24", "flac"), ("tagged", "m4a")] {
            let url = try fixture(name, fileExtension)
            let file = try Data(contentsOf: url)
            var reads: [Range<Int64>] = []
            let metadata = try await TrackMetadata.reading(
                fileExtension: fileExtension, size: Int64(file.count), prefix: 64
            ) { range in
                reads.append(range)
                return file.subdata(in: Int(range.lowerBound)..<Int(range.upperBound))
            }
            let whole =
                fileExtension == "flac"
                ? TrackMetadata(flac: try FLACMetadata(file), fileSize: file.count)
                : try await TrackMetadata(m4a: url)
            #expect(metadata == whole, "\(name).\(fileExtension)")
            if fileExtension == "m4a" {
                // ftyp, free and the mdat header are in the start; the next read is the moov's header at 1,889.
                #expect(reads.dropFirst().allSatisfy { $0.lowerBound >= 1_889 })
            } else {
                #expect(reads.count > 1)  // more than the 64 bytes first read
            }
        }
    }

    /// A fragmented M4A keeps its durations in fragments along the file: its length comes from its index (`sidx`), or
    /// is unknown (0) without one, rather than the fragments in its start.
    @Test func aFragmentedFileTakesItsLengthFromItsIndex() async throws {
        for (name, expected) in [("fragmented", 1.0), ("unindexed", 0)] {
            let url = try fixture(name, "m4a")
            let file = try Data(contentsOf: url)
            let metadata = try await TrackMetadata.reading(
                fileExtension: "m4a", size: Int64(file.count), prefix: 2_000
            ) { file.subdata(in: Int($0.lowerBound)..<Int($0.upperBound)) }
            #expect(abs(metadata.duration - expected) < 0.05, "\(name): \(metadata.duration)")
            let whole = try await TrackMetadata(m4a: url).duration
            #expect(abs(whole - 1) < 0.05)  // downloaded, AVFoundation reads every fragment
        }
    }

    /// A box whose 64-bit size is past the file, or past the largest `Int`: skipped, not a crash (it's the server's).
    @Test func aCorruptBoxSizeDoesntCrash() async throws {
        for size in [[0x7F] + [UInt8](repeating: 0xFF, count: 7), [UInt8](repeating: 0xFF, count: 8)] {
            let box = Data([0, 0, 0, 1]) + Data("free".utf8) + Data(size) + Data(count: 16)
            #expect(MP4Box.children(of: box).isEmpty)
            _ = try? await TrackMetadata.reading(fileExtension: "m4a", size: Int64(box.count)) {
                box.subdata(in: Int($0.lowerBound)..<Int($0.upperBound))
            }
        }
    }

    func fixture(_ name: String, _ fileExtension: String) throws -> URL {
        try #require(Bundle.module.url(forResource: "Fixtures/\(name)", withExtension: fileExtension))
    }

    /// Appends a `----:com.apple.iTunes:<name>` atom to `ilst` and grows the boxes around it. The audio comes
    /// before `moov` in this file, so no chunk offset moves.
    func addingFreeformAtom(to m4a: Data, name: String, value: String) throws -> Data {
        func atom(_ type: String, _ body: Data) -> Data {
            withUnsafeBytes(of: UInt32(8 + body.count).bigEndian) { Data($0) } + Data(type.utf8) + body
        }
        let flags: (UInt8) -> Data = { Data([0, 0, 0, $0]) }
        let freeform = atom(
            "----",
            atom("mean", flags(0) + Data("com.apple.iTunes".utf8)) + atom("name", flags(0) + Data(name.utf8))
                + atom("data", flags(1) + flags(0) + Data(value.utf8)))  // type 1: UTF-8, then the locale

        let boxes = Box.parse(m4a)
        let moov = try #require(boxes.first { $0.type == "moov" })
        #expect(boxes.firstIndex { $0.type == "mdat" }! < boxes.firstIndex { $0.type == "moov" }!)
        let udta = try #require(Box.parse(moov.body).first { $0.type == "udta" })
        let meta = try #require(Box.parse(udta.body).first { $0.type == "meta" })
        let ilst = try #require(Box.parse(meta.body.dropFirst(4)).first { $0.type == "ilst" })  // meta is a full box

        var result = m4a
        result.insert(contentsOf: freeform, at: ilst.body.endIndex)
        // Slices keep the file's indices, so each body's startIndex - 8 is its box's size field.
        for box in [moov, udta, meta, ilst] {
            let at = box.body.startIndex - 8
            let size = result[at..<at + 4].reduce(0) { $0 << 8 | Int($1) } + freeform.count
            result.replaceSubrange(at..<at + 4, with: withUnsafeBytes(of: UInt32(size).bigEndian) { Data($0) })
        }
        return result
    }
}
