import Foundation
import Testing

@testable import SalemCore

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

    func download(_ entry: RemoteEntry, to local: URL) async throws {
        throw URLError(.unsupportedURL)
    }

    func read(_ entry: RemoteEntry, range: Range<Int64>) async throws -> Data {
        throw URLError(.unsupportedURL)
    }
}
