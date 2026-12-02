import Testing

@testable import SalemSync

@Suite struct FolderChoiceTests {
    @Test func coversWhatsInsideAChosenFolder() {
        let choice = FolderChoice(["Rock"])
        #expect(choice.covers("Rock"))
        #expect(choice.covers("Rock/Album/01.flac"))
        #expect(!choice.covers("Rockabilly"))  // a prefix of the name isn't inside
        #expect(FolderChoice([""]).covers("Jazz/a.flac"))
        #expect(choice.hasChosen(inside: "Ro") == false && FolderChoice(["Rock/A"]).hasChosen(inside: "Rock"))
    }

    @Test func choosingAFolderDropsTheOnesInsideIt() {
        var choice = FolderChoice(["Rock/A", "Rock/B", "Jazz"])
        choice.toggle("Rock")
        #expect(choice.folders == ["Rock", "Jazz"])
        choice.toggle("Rock")
        #expect(choice.folders == ["Jazz"])
    }
}
