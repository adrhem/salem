import CloudKit
import SalemCore
import SalemLibrary
import SalemPlayback
import SalemSourceHTTP
import SalemSourceSubsonic
import SalemSourceWebDAV
import SalemSync

// The words for SalemKit's values: SalemKit has no UI text, so the app's String Catalog is the only one (plan D28).

/// What to tell the user about `error`: SalemKit's errors worded here, any other in the system's words.
func message(for error: any Error) -> String {
    switch error {
    case ImportError.damaged: String(localized: "The file is damaged.")
    case ImportError.notSupported: String(localized: "This kind of file isn't supported.")
    case ImportError.changesAudio: String(localized: "Couldn't be stored without changing the audio.")
    case ImportError.stoppedTheApp: String(localized: "The app stopped twice while importing it.")
    case ImportError.server: String(localized: "The server couldn't send it.")
    case ImportError.other(let words): words
    case OnDemandError.offline: String(localized: "No network connection.")
    case OnDemandError.wifiOnly: String(localized: "Download on Wi-Fi Only is on.")
    case OnDemandError.notOnAServer: String(localized: "It's no longer on the server.")
    case OnDemandError.unreachable, RemoteSourceError.unreachable: String(localized: "Can't reach the server.")
    case RemoteSourceError.unauthorized: String(localized: "Wrong user or password.")
    case HTTPError.notHTTPS: String(localized: "Use https://, or http:// only for a server on your network.")
    case HTTPError.status(403): String(localized: "The server doesn't allow access.")
    case HTTPError.status(404): String(localized: "Not found on the server.")
    case HTTPError.status(let status) where status >= 500: String(localized: "The server had an error (\(status)).")
    case HTTPError.status(let status): String(localized: "The server answered with error \(status).")
    case WebDAVError.invalidResponse: String(localized: "That address isn't a WebDAV server.")
    case SubsonicError.invalidResponse: String(localized: "That address isn't a Subsonic server.")
    case SubsonicError.notFound: String(localized: "Not found on the server.")
    case SubsonicError.failed(_, let words) where !words.isEmpty: String(localized: "The server says: \(words)")
    case SubsonicError.failed(let code, _): String(localized: "The server answered with error \(code).")
    case HTTPError.noRanges: String(localized: "The server can't send part of a file.")
    case SyncPackage.Failure.unreadable: String(localized: "It isn't a Salem library, or it's damaged.")
    case DevicesError.serverGone: String(localized: "The server to sync through was removed.")
    case let error as CKError where error.code == .notAuthenticated:
        String(localized: "Sign in to iCloud on this device.")
    case let error as CKError where error.code == .quotaExceeded: String(localized: "Your iCloud storage is full.")
    case SyncPackage.Failure.newerFormat: String(localized: "A newer Salem made it. Update Salem to import it.")
    default: error.localizedDescription
    }
}

extension PlaybackController.Notice {
    var title: String {
        let track = track ?? String(localized: "Untitled")
        return switch kind {
        case .nothingDownloaded: String(localized: "Nothing Downloaded to Play")
        case .notDownloaded: String(localized: "\u{201C}\(track)\u{201D} Isn't Downloaded")
        case .couldNotPlay: String(localized: "Couldn\u{2019}t Play \u{201C}\(track)\u{201D}")
        }
    }

    var detail: String { error.map { message(for: $0) } ?? "" }
}

extension PlayPeriod {
    var title: String {
        switch self {
        case .week: String(localized: "Last 7 Days")
        case .month: String(localized: "Last 30 Days")
        case .allTime: String(localized: "All Time")
        }
    }
}

extension PlaylistSummary {
    /// Its title; Most Played's, which SalemLibrary leaves out, worded here.
    var name: String {
        if case .mostPlayed = source { String(localized: "Most Played") } else { title }
    }

    var detail: String? {
        if case .mostPlayed(let period) = source { period.title } else { subtitle }
    }
}
