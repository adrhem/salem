import Foundation
import Testing

@testable import SalemSync

@Suite struct ZipArchiveTests {
    @Test func readsBackWhatItWrites() throws {
        let text = Data(String(repeating: "hola ñ ✓ ", count: 40).utf8)
        let noise = Data((0..<300).map { UInt8(truncatingIfNeeded: $0 &* 7919 >> 3) })
        let files: [(path: String, data: Data)] = [
            ("manifest.json", Data(#"{"format":1}"#.utf8)), ("parts/canción.json", text), ("empty", Data()),
            ("noise.bin", noise),
        ]
        let zip = ZipArchive.archive(files)
        #expect(zip.count < text.count + noise.count)  // the text is deflated
        #expect(try ZipArchive.files(in: zip) == Dictionary(uniqueKeysWithValues: files.map { ($0.path, $0.data) }))
        #expect(ZipArchive.archive(files) == zip)  // the same files, the same bytes
    }

    /// Made by `ditto -c -k` from `manifest.json` and `parts/text.txt`: data descriptors, extra fields and a folder entry.
    @Test func readsAZipMadeByFinder() throws {
        let zip = try #require(Data(base64Encoded: Self.ditto))
        let files = try ZipArchive.files(in: zip)
        #expect(files.keys.sorted() == ["manifest.json", "parts/text.txt"])
        #expect(files["manifest.json"] == Data(#"{"format":1}"#.utf8))
        #expect(files["parts/text.txt"] == Data(String(repeating: "hola ñ ✓ ", count: 40).utf8))
    }

    @Test func refusesWhatIsntAnIntactZip() throws {
        #expect(throws: ZipArchive.Failure.notAZip) { try ZipArchive.files(in: Data("not a zip".utf8)) }
        var zip = ZipArchive.archive([("a.txt", Data("abc".utf8))])
        zip[30 + 5] ^= 0xFF  // the first byte of a.txt's contents
        #expect(throws: ZipArchive.Failure.corrupt) { try ZipArchive.files(in: zip) }
        var encrypted = ZipArchive.archive([("a.txt", Data("abc".utf8))])
        let directory = encrypted.count - 22 - 46 - 5
        encrypted[directory + 8] |= 1
        #expect(throws: ZipArchive.Failure.unsupported) { try ZipArchive.files(in: encrypted) }
    }

    /// A zip may come from anyone: one that inflates past the size it claims is refused, and only the files asked for
    /// are read.
    @Test func readsOnlyWhatItsAskedAndNoMoreThanClaimed() throws {
        let big = Data(repeating: 0, count: 1 << 20)
        var zip = ZipArchive.archive([("a.txt", Data("abc".utf8)), ("big.bin", big)])
        #expect(try ZipArchive.files(in: zip, named: ["a.txt"]).keys.sorted() == ["a.txt"])
        #expect(throws: ZipArchive.Failure.unsupported) { try ZipArchive.files(in: zip, maxSize: 1000) }
        // big.bin claims 16 bytes in the central directory: its size field, after a.txt's entry.
        let entry = zip.count - 22 - (46 + 7)
        zip.replaceSubrange(entry + 24..<entry + 28, with: [16, 0, 0, 0])
        #expect(throws: ZipArchive.Failure.corrupt) { try ZipArchive.files(in: zip) }
    }

    @Test func crcMatchesTheStandardCheckValue() {
        #expect(ZipArchive.crc32(Data("123456789".utf8)) == 0xCBF4_3926)
    }

    static let ditto = """
        UEsDBBQACAAIAAefiF0AAAAAAAAAAAAAAAANABAAbWFuaWZlc3QuanNvblVYDAA9tRhrPbUYa/UBAACrVkrLL8pNLFGyMqwFAFBLBwg5wx6vDgAAAAwA\
        AABQSwMECgAAAAAAB5+IXQAAAAAAAAAAAAAAAAYAEABwYXJ0cy9VWAwAPbUYaz21GGv1AQAAUEsDBBQACAAIAAefiF0AAAAAAAAAAAAAAAAOABAAcGFy\
        dHMvdGV4dC50eHRVWAwAPbUYaz21GGv1AQAAy8jPSVQ4vFHh0ZzJChmj7GHHBgBQSwcIZ7wSRBQAAADgAQAAUEsBAhUDFAAIAAgAB5+IXTnDHq8OAAAA\
        DAAAAA0ADAAAAAAAAAAAQKSBAAAAAG1hbmlmZXN0Lmpzb25VWAgAPbUYaz21GGtQSwECFQMKAAAAAAAHn4hdAAAAAAAAAAAAAAAABgAMAAAAAAAAAABA\
        7UFZAAAAcGFydHMvVVgIAD21GGs9tRhrUEsBAhUDFAAIAAgAB5+IXWe8EkQUAAAA4AEAAA4ADAAAAAAAAAAAQKSBjQAAAHBhcnRzL3RleHQudHh0VVgI\
        AD21GGs9tRhrUEsFBgAAAAADAAMAzwAAAO0AAAAAAA==
        """
}
