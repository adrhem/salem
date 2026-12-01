import Foundation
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

    /// A file under `root`; `modified` in seconds, as a WebDAV server reports it.
    func file(_ name: String, size: Int64 = 100, modified: TimeInterval = 1, etag: String? = nil) -> RemoteEntry {
        RemoteEntry(
            path: "\(root)/\(name)", size: size, modified: Date(timeIntervalSinceReferenceDate: modified), etag: etag)
    }

    func paths(_ entries: [RemoteEntry]) -> [String] {
        entries.map { String($0.path.dropFirst(root.count + 1)) }
    }
}

struct RemoteListingTests {
    @Test func walksEveryFolderOnceAndGoesOnPastOneThatFails() async {
        let server = FakeServer(
            folders: [
                "": ["A/", "B/", "top.flac"],
                "A": ["A/1.flac", "A/Sub/"],
                "A/Sub": ["A/Sub/2.flac"],
                "B": ["B/3.flac"],
            ], failing: ["A/Sub"])
        let listing = await server.listFiles(under: ["A", ""])  // "A" is also under "": listed once
        #expect(listing.files.map(\.path).sorted() == ["A/1.flac", "B/3.flac", "top.flac"])
        #expect(listing.failures.map(\.path) == ["A/Sub"] && !listing.isComplete)

        #expect(await server.listFiles(under: ["B"]).isComplete)
    }
}

/// A server made of a dictionary: folder path → children, where a child ending in "/" is a folder. A folder in
/// `failing`, or one it doesn't have, throws.
struct FakeServer: RemoteSource {
    var folders: [RemotePath: [String]]
    var failing: Set<RemotePath> = []

    func list(_ path: RemotePath) async throws -> [RemoteEntry] {
        guard !failing.contains(path), let children = folders[path] else { throw URLError(.fileDoesNotExist) }
        return children.map { child in
            let isDirectory = child.hasSuffix("/")
            return RemoteEntry(
                path: isDirectory ? String(child.dropLast()) : child, isDirectory: isDirectory, size: 1,
                modified: Date(timeIntervalSinceReferenceDate: 1))
        }
    }

    func download(_ path: RemotePath, to local: URL) async throws {
        throw URLError(.unsupportedURL)
    }
}
