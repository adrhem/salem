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
        let track = Track(blobID: "aa", metadata: metadata, artworkFile: "cover.jpg")
        #expect(track.title == "Time" && track.artist == "One, Two" && track.album == "Album")
        #expect(track.trackNumber == 4 && track.discNumber == 1 && track.year == 1973)
        #expect(track.albumArtist == nil && track.duration == 413.5 && track.artworkFile == "cover.jpg")
        #expect(
            Track(blobID: "aa", metadata: TrackMetadata(duration: 1, tags: ["DATE": ["1973-03-01"]]), artworkFile: nil)
                .year == 1973)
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

struct ArtworkStoreTests {
    let store = ArtworkStore(directory: try! temporaryDirectory())
    let flac = try! Data(contentsOf: Bundle.module.url(forResource: "Fixtures/tagged", withExtension: "flac")!)

    @Test func storesEachImageOnce() throws {
        let cover = try #require(FLACMetadata(flac).pictures.first?.data)
        let name = try #require(try store.store(cover))
        #expect(name.hasSuffix(".png") && name.count == 64 + 4)
        #expect(try Data(contentsOf: store.url(for: name)) == cover)
        #expect(try store.store(cover) == name)
        #expect(try FileManager.default.contentsOfDirectory(atPath: store.directory.path) == [name])
    }

    @Test func rejectsWhatIsNotAnImage() throws {
        #expect(try store.store(Data("not an image".utf8)) == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: store.directory.path).isEmpty)
    }
}
