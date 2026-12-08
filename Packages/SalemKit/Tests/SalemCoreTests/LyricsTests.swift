import Testing

@testable import SalemCore

@Test func readsSyncedLyricsInTimeOrder() {
    let text = """
        [ar:Someone]
        [ti:Song]
        [00:12.50]First
        [01:02]Second
        [00:20.123][02:00.00] Chorus <00:20.50>with <00:21.00>words
        [00:30.00]
        not stamped
        """
    #expect(
        Lyrics(text)
            == .synced([
                .init(time: 12.5, text: "First"), .init(time: 20.123, text: "Chorus with words"),
                .init(time: 30, text: ""), .init(time: 62, text: "Second"), .init(time: 120, text: "Chorus with words"),
            ]))
}

@Test func anOffsetMovesEveryLine() {
    #expect(
        Lyrics("[offset:+500]\r\n[00:01.00]a\r\n[00:00.20]b")
            == .synced([.init(time: 0, text: "b"), .init(time: 0.5, text: "a")]))
    #expect(Lyrics("[offset:-1000]\n[00:01.00]a") == .synced([.init(time: 2, text: "a")]))
}

@Test func textWithoutStampsIsPlain() {
    #expect(Lyrics("\n  Verse one\n[Chorus]\nLine  \n") == .plain("Verse one\n[Chorus]\nLine"))
}

@Test func readsTheTagsInOrder() {
    #expect(Lyrics(tags: [:]) == nil)
    #expect(Lyrics(tags: ["LYRICS": ["  \n"]]) == nil)
    #expect(Lyrics(tags: ["LYRICS": [" ", "a"], "UNSYNCEDLYRICS": ["b"]]) == .plain("a"))
    #expect(Lyrics(tags: ["UNSYNCEDLYRICS": ["b"]]) == .plain("b"))
}

@Test func findsTheLinePlaying() {
    let lyrics = Lyrics("[00:10.00]a\n[00:20.00]b\n[00:20.00]c")
    #expect(lyrics.line(at: 0) == nil)
    #expect(lyrics.line(at: 10) == 0)
    #expect(lyrics.line(at: 19.9) == 0)
    #expect(lyrics.line(at: 25) == 2)  // two lines at once: the last
    #expect(Lyrics.plain("a").line(at: 5) == nil)
}
