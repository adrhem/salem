import Foundation
import SalemCore
import SalemSourceHTTP
import Testing

@testable import SalemSourceSubsonic

/// Against a real server, only with `make test-subsonic SUBSONIC=http://<user>:<password>@<host>:<port>`: walks its
/// whole tree twice, then reads and downloads a file. Every source of the server shares one ID map (`IDs`), so only
/// the first walk starts from nothing.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["SALEM_SUBSONIC"] != nil))
struct LiveServerTests {
    @Test func walksReadsAndDownloadsFromARealServer() async throws {
        let address = try #require(URLComponents(string: ProcessInfo.processInfo.environment["SALEM_SUBSONIC"] ?? ""))
        func source(password: String? = address.password) throws -> SubsonicSource {
            var root = address
            (root.user, root.password) = (nil, nil)
            return SubsonicSource(
                root: try #require(root.url),
                credentials: .password(user: address.user ?? "", password: password ?? ""), wifiOnly: false,
                downloads: DownloadSession(
                    configuration: .ephemeral, staging: .temporaryDirectory.appending(path: "staging-\(UUID())")))
        }

        let listing = try await source().listFiles(under: [""])
        for failure in listing.failures { print("✘ \(failure.path): \(failure.error)") }
        for file in listing.files.sorted(by: { $0.path < $1.path }) {
            print("\(file.path)  \(file.size) B  \(file.modified)  \(file.etag ?? "-")")
        }
        #expect(listing.isComplete && !listing.files.isEmpty)
        // The same paths, dates and ETags from a second walk.
        #expect(Set(try await source().listFiles(under: [""]).files) == Set(listing.files))

        let file = try #require(listing.files.min { $0.size < $1.size })
        #expect(try await source().read(file, range: 0..<4).count == 4)
        let local = URL.temporaryDirectory.appending(path: "live-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: local) }
        try await source().download(file, to: local)
        #expect(try local.resourceValues(forKeys: [.fileSizeKey]).fileSize.map(Int64.init) == file.size)

        await #expect(throws: RemoteSourceError.unauthorized) { try await source(password: "wrong").list("") }
    }
}
