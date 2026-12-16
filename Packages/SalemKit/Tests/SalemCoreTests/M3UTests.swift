import Foundation
import Testing

@testable import SalemCore

struct M3UTests {
    @Test func entriesSkipDirectivesAndReadEveryKindOfPath() {
        let text = """
            \u{FEFF}#EXTM3U
            #EXTINF:215,Gorillaz - On Melancholy Hill

            /Users/a/Music/Gorillaz/Plastic Beach/10 On Melancholy Hill.flac
            file:///Users/a/Music/Caf%C3%A9/01%20Uno.m4a
            ..\\Daft Punk\\Discovery\\01 One More Time.mp3
            """
        #expect(
            M3U.entries(in: Data(text.utf8)) == [
                "/Users/a/Music/Gorillaz/Plastic Beach/10 On Melancholy Hill.flac",
                "/Users/a/Music/Café/01 Uno.m4a",
                "../Daft Punk/Discovery/01 One More Time.mp3",
            ])
    }

    @Test func anOldM3UIsReadAsLatin1() {
        #expect(M3U.entries(in: Data([0x43, 0x61, 0x66, 0xE9, 0x2E, 0x6D, 0x70, 0x33])) == ["Café.mp3"])
    }

    @Test func entriesMatchThePathWithTheMostFoldersInCommon() {
        let paths = ["Albums/A/01 Intro.flac", "Albums/B/01 Intro.flac", "Albums/B/02 Song.flac", "Caf\u{E9}/x.m4a"]
        #expect(
            M3U.match(
                [
                    "/Users/a/Music/B/01 Intro.flac",  // B's, not A's
                    "../../albums/b/02 SONG.flac",  // case aside
                    "Cafe\u{301}/x.m4a",  // decomposed, as some file systems write it
                    "/Users/a/Music/Missing.flac",
                ], among: paths) == ["Albums/B/01 Intro.flac", "Albums/B/02 Song.flac", "Caf\u{E9}/x.m4a", nil])
    }

    /// Two paths as close to an entry are a guess, not a match; and a match can need more than the file's name.
    @Test func aTieOrTooLittleInCommonIsNoMatch() {
        let paths = ["A/CD1/01.flac", "B/CD1/01.flac", "Rock/Intro.mp3"]
        #expect(
            M3U.match(["X/CD1/01.flac", "/Users/a/Music/Jazz/Intro.mp3"], among: paths) == [nil, "Rock/Intro.mp3"])
        #expect(M3U.match(["/Users/a/Music/Jazz/Intro.mp3"], among: paths, minimum: 2) == [nil])
    }
}
