import Foundation
import SalemCore
import Testing

@testable import SalemSync

struct SyncPlannerTests {
    let root = "Music"

    @Test func newChangedAndUnchangedFiles() {
        let stored = [
            file("same.flac"), file("bigger.flac"), file("touched.flac"), file("retagged.m4a", etag: "a"),
            file("no-etag-now.m4a", etag: "a"),
        ]
        let remote = [
            file("same.flac"), file("bigger.flac", size: 200), file("touched.flac", modified: 2),
            file("retagged.m4a", etag: "b"), file("no-etag-now.m4a"), file("new.flac"),
        ]
        let plan = SyncPlan(listing: RemoteListing(files: remote), stored: stored, roots: [root])
        #expect(paths(plan.downloads) == ["new.flac"])
        #expect(paths(plan.redownloads) == ["bigger.flac", "retagged.m4a", "touched.flac"])
        #expect(plan.unchanged == 2)  // an ETag that went missing isn't a change
        #expect(plan.deletions.isEmpty)
        #expect(plan.bytesToDownload == 100 + 200 + 100 + 100)
    }

    @Test func aFileGoneFromTheServerIsDeletedOnlyAfterACompleteListing() {
        let stored = [file("kept.flac"), file("gone.flac")]
        let complete = SyncPlan(listing: RemoteListing(files: [file("kept.flac")]), stored: stored, roots: [root])
        #expect(complete.deletions == ["Music/gone.flac"])

        let partial = RemoteListing(
            files: [file("kept.flac"), file("new.flac")],
            failures: [.init(path: "Music/Other", error: URLError(.timedOut))])
        let plan = SyncPlan(listing: partial, stored: stored, roots: [root])
        #expect(plan.deletions.isEmpty)  // plan D8.6
        #expect(paths(plan.downloads) == ["new.flac"])  // what was listed still downloads
    }

    @Test func aFolderNoLongerSelectedIsDeletedEvenAfterAPartialListing() {
        let stored = [
            file("a.flac"),
            RemoteEntry(path: "Old/b.flac", size: 1, modified: .init(timeIntervalSinceReferenceDate: 1)),
        ]
        let listing = RemoteListing(
            files: [file("a.flac")], failures: [.init(path: "Music/X", error: URLError(.timedOut))])
        #expect(SyncPlan(listing: listing, stored: stored, roots: [root]).deletions == ["Old/b.flac"])
    }

    @Test func onlyAudioFilesUnderTheSelectedFoldersCount() {
        let remote = [
            file("cover.jpg"), file("notes.txt"), file("LOUD.FLAC"), file("a.m4a"),
            RemoteEntry(path: "Elsewhere/x.flac", size: 1, modified: .now),  // not under a root
            RemoteEntry(path: "Musical/y.flac", size: 1, modified: .now),  // shares a prefix, not a folder
        ]
        let plan = SyncPlan(listing: RemoteListing(files: remote), stored: [], roots: [root])
        #expect(paths(plan.downloads) == ["LOUD.FLAC", "a.m4a"])
    }

    @Test func overlappingRootsAndTheServerRootPlanEachFileOnce() {
        let remote = [file("Album/a.flac"), file("Album/a.flac"), file("b.flac")]
        let overlapping = SyncPlan(listing: RemoteListing(files: remote), stored: [], roots: [root, "Music/Album"])
        #expect(paths(overlapping.downloads) == ["Album/a.flac", "b.flac"])
        let everything = SyncPlan(listing: RemoteListing(files: remote), stored: [], roots: [""])
        #expect(everything.downloads == overlapping.downloads)
    }

    /// Plan D25: a folder on demand reads the tags of its new and changed files; one kept downloaded downloads its
    /// new files and those known only by their tags (on demand before, or evicted).
    @Test func foldersOnDemandReadTagsAndKeptOnesDownload() {
        let stored = [
            file("Kept/tags.flac"), file("Kept/stored.flac"), file("Live/same.flac"), file("Live/edited.flac"),
        ]
        let remote =
            stored.dropLast() + [file("Live/edited.flac", modified: 2), file("Kept/new.flac"), file("Live/new.flac")]
        let plan = SyncPlan(
            listing: RemoteListing(files: Array(remote)), stored: stored, roots: ["Music/Kept", "Music/Live"],
            kept: ["Music/Kept"], withoutFiles: ["Music/Kept/tags.flac", "Music/Live/same.flac"])
        #expect(paths(plan.downloads) == ["Kept/new.flac", "Kept/tags.flac"])
        #expect(paths(plan.onDemand) == ["Live/edited.flac", "Live/new.flac"])
        #expect(plan.redownloads.isEmpty && plan.unchanged == 2)  // Kept/stored and Live/same
        #expect(plan.bytesToDownload == 200)
    }

    /// An album or custom playlist kept from the library (plan D25): its paths download in a folder on demand.
    @Test func filesKeptFromTheLibraryDownload() {
        let stored = [file("Live/tags.flac"), file("Live/other.flac")]
        let plan = SyncPlan(
            listing: RemoteListing(files: stored + [file("Live/new.flac")]), stored: stored, roots: ["Music/Live"],
            kept: [], keptFiles: ["Music/Live/tags.flac", "Music/Live/new.flac"],
            withoutFiles: ["Music/Live/tags.flac", "Music/Live/other.flac"])
        #expect(paths(plan.downloads) == ["Live/new.flac", "Live/tags.flac"])
        #expect(plan.onDemand.isEmpty && plan.unchanged == 1)
    }

    /// A file under `root`; `modified` in seconds, as a WebDAV server reports it.
    /// A selected folder that lists empty but holds files here, as a disk that didn't mount on the server: nothing
    /// is deleted (plan D8.6), and it's reported. Taken out of the selection, its files go.
    @Test func aSelectedFolderThatComesBackEmptyDeletesNothing() {
        let stored = [file("a.flac"), RemoteEntry(path: "Other/b.flac", size: 1, modified: .now)]
        let listing = RemoteListing(files: [RemoteEntry(path: "Other/b.flac", size: 1, modified: .now)])
        let plan = SyncPlan(listing: listing, stored: stored, roots: [root, "Other"])
        #expect(plan.emptied == [root] && plan.deletions.isEmpty)

        let deselected = SyncPlan(listing: listing, stored: stored, roots: ["Other"])
        #expect(deselected.emptied.isEmpty && deselected.deletions == ["Music/a.flac"])
        // Nothing stored under it yet: an empty folder is just empty.
        #expect(SyncPlan(listing: RemoteListing(), stored: [], roots: [root]).emptied.isEmpty)
    }

    func file(_ name: String, size: Int64 = 100, modified: TimeInterval = 1, etag: String? = nil) -> RemoteEntry {
        RemoteEntry(
            path: "\(root)/\(name)", size: size, modified: Date(timeIntervalSinceReferenceDate: modified), etag: etag)
    }

    func paths(_ entries: [RemoteEntry]) -> [String] {
        entries.map { String($0.path.dropFirst(root.count + 1)) }
    }
}
