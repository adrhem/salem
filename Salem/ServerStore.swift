import Foundation
import OSLog
import SalemCore
import SalemLibrary
import SalemSourceHTTP
import SalemSourceSubsonic
import SalemSourceWebDAV
import SalemSync

/// Manages remote server definitions, Keychain credentials, and `RemoteSource` construction (plans D7, D9, D29).
@MainActor
final class ServerStore {
    private var scanner: () -> LibraryScanner? = { nil }
    private var sync: () -> SyncCenter? = { nil }
    private var downloads: () -> DownloadSession? = { nil }
    private let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Salem", category: "servers")

    func configure(
        scanner: @escaping () -> LibraryScanner?,
        sync: @escaping () -> SyncCenter?,
        downloads: @escaping () -> DownloadSession?
    ) {
        self.scanner = scanner
        self.sync = sync
        self.downloads = downloads
    }

    /// A server to browse while adding or editing it. Listings only, so on any network, Wi-Fi only or not.
    func browser(_ kind: Source.Kind, url: URL, user: String?, password: String?) throws -> (any RemoteSource)? {
        try downloads().map { try Self.remote(kind, url: url, user: user, password: password, wifiOnly: false, $0) }
    }

    /// A saved server to browse, signed in with its password from the Keychain if it has a user.
    func browser(for source: Source) throws -> (any RemoteSource)? {
        guard let url = source.url else { throw RemoteSourceError.unauthorized }
        return try browser(source.kind, url: url, user: source.user, password: try Self.password(of: source))
    }

    /// The backend for a server of `kind`. A Subsonic server always has a user: without one, it asks to sign in.
    static func remote(
        _ kind: Source.Kind, url: URL, user: String?, password: String?, wifiOnly: Bool, _ downloads: DownloadSession
    ) throws -> any RemoteSource {
        switch kind {
        case .subsonic:
            guard let user, let password else { throw RemoteSourceError.unauthorized }
            return SubsonicSource(
                root: url, credentials: .password(user: user, password: password), wifiOnly: wifiOnly,
                downloads: downloads)
        case .webdav, .documents, .opened:
            return WebDAVSource(root: url, user: user, password: password, wifiOnly: wifiOnly, downloads: downloads)
        }
    }

    /// A saved server's password from the Keychain; nil for a server without users. Throws `unauthorized` if one with
    /// a user has none stored.
    static func password(of source: Source) throws -> String? {
        guard let url = source.url, let user = source.user else { return nil }
        guard let password = try Keychain().password(for: url, user: user) else {
            throw RemoteSourceError.unauthorized
        }
        return password
    }

    /// Saves a new or changed server, with its password when given (the one stored is kept otherwise; a server without
    /// users has none), and syncs it.
    /// The database first: a password stored for a server that failed to save would stay in the Keychain for good.
    /// One that fails to store leaves the server asking to sign in.
    func save(_ source: Source, password: String?, replacing previous: Source? = nil) async throws {
        guard let sync = sync(), let url = source.url else { return }
        let user = source.user
        var source = source
        if source.id == nil {
            source.id = try await sync.library.database.add(source)
        } else {
            try await sync.library.database.update(source)
        }
        if let password, let user { try Keychain().setPassword(password, for: url, user: user) }
        if let old = previous?.url, let oldUser = previous?.user, old != url || oldUser != user {
            if password == nil, let user, let stored = try Keychain().password(for: old, user: oldUser) {
                try Keychain().setPassword(stored, for: url, user: user)
            }
            if await !isPasswordShared(url: old, user: oldUser) {
                try Keychain().deletePassword(for: old, user: oldUser)
            }
        }
        Task { await sync.sync(source, retryingFailures: true) }
    }

    /// Removes a server, its music and its password, unless another server shares it.
    func remove(_ source: Source) async {
        await sync()?.remove(source)
        guard let url = source.url, let user = source.user, await !isPasswordShared(url: url, user: user) else {
            return
        }
        do {
            try Keychain().deletePassword(for: url, user: user)
        } catch {
            log.error("Delete password: \(error)")
        }
    }

    /// Whether a saved server uses this address and user, and so the one Keychain item for them (plan D8.11). Always,
    /// in a profile: the Keychain is shared with the everyday library, which may use it.
    private func isPasswordShared(url: URL, user: String) async -> Bool {
        guard AppDelegate.profile == nil, let database = scanner()?.database else { return true }
        do {
            let sources = try await database.sources()
            return sources.contains { $0.url?.absoluteString == url.absoluteString && $0.user == user }
        } catch {
            log.error("Check shared password: \(error)")
            return true  // err on the side of keeping the Keychain entry rather than deleting a shared one
        }
    }
}
