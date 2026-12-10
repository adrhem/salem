import Foundation
import SalemCore
import SalemLibrary

// SalemSync: sync planner and runner, Keychain.

/// What a sync does, from a listing of the server and what's stored (the sync planner, plan D8.3). Pure: the runner
/// carries it out.
public struct SyncPlan: Equatable, Sendable {
    /// Paths of folders kept downloaded whose file isn't here: new, or known only by their tags (on demand before,
    /// or evicted from the cache, plan D25). In path order.
    public var downloads: [RemoteEntry] = []
    /// Stored paths of folders kept downloaded whose file changed on the server (size, date or ETag), in path order:
    /// downloaded again. If the content turns out the same, the blob stays (plan D8.5).
    public var redownloads: [RemoteEntry] = []
    /// Paths of folders on demand, new or changed: their tags and covers are read from the server, not their audio
    /// (plan D25). In path order.
    public var onDemand: [RemoteEntry] = []
    /// Stored paths to drop, in path order: those under a folder no longer selected, and those gone from the server,
    /// but only after a complete listing (plan D8.6).
    public var deletions: [RemotePath] = []
    public var unchanged = 0
    /// Selected folders that listed no audio but hold some here: a disk that didn't mount on the server looks the
    /// same as a folder emptied on purpose. Read as unlisted: nothing is deleted (plan D8.6). Emptied on purpose,
    /// the user removes the folder from the selection.
    public var emptied: [RemotePath] = []

    /// What the downloads add up to, for the free-space check before starting (plan D8.9).
    public var bytesToDownload: Int64 { (downloads + redownloads).reduce(0) { $0 + $1.size } }

    /// - Parameters:
    ///   - listing: the server's files under `roots` (`RemoteSource.listFiles(under:)`).
    ///   - stored: each stored path as the server described it when it was downloaded (`syncEntry`).
    ///   - roots: the folders selected on this server (plan D8.1).
    ///   - kept: the folders kept downloaded, the rest on demand (plan D25); nil, every one.
    ///   - keptFiles: paths kept downloaded outside `kept`: the tracks of albums and custom playlists kept.
    ///   - withoutFiles: the paths of `stored` whose track has no file here: on demand, or evicted.
    public init(
        listing: RemoteListing, stored: [RemoteEntry], roots: [RemotePath], kept: [RemotePath]? = nil,
        keptFiles: Set<RemotePath> = [], withoutFiles: Set<RemotePath> = []
    ) {
        let selected = FolderChoice(roots).covers
        let keptFolders = kept.map { FolderChoice($0).covers } ?? selected
        let keep = { keptFolders($0) || keptFiles.contains($0) }
        var remote: [RemotePath: RemoteEntry] = [:]  // overlapping roots may list a file twice
        for file in listing.files
        where !file.isDirectory && selected(file.path)
            && audioFileExtensions.contains((file.path as NSString).pathExtension.lowercased())
        {
            remote[file.path] = file
        }
        let known = Dictionary(stored.map { ($0.path, $0) }) { first, _ in first }

        for file in remote.values.sorted(by: { $0.path < $1.path }) {
            let old = known[file.path]
            let changed = old.map { $0.differs(from: file) }
            switch (keep(file.path), changed) {
            case (true, nil): downloads.append(file)
            case (true, true?): redownloads.append(file)
            case (true, false?) where withoutFiles.contains(file.path): downloads.append(file)
            case (false, nil), (false, true?): onDemand.append(file)
            case (_, false?): unchanged += 1
            }
        }
        // ponytail: one folder that can't be listed holds back every deletion on this server, even far from it, as
        // D8.6 says. Finer: keep only the paths under a failed folder, since everything else was listed.
        emptied = roots.filter { root in
            let under = FolderChoice([root]).covers
            return !remote.keys.contains(where: under) && known.keys.contains(where: under)
                && !listing.failures.contains { under($0.path) }  // unlisted already
        }
        let trusted = listing.isComplete && emptied.isEmpty
        deletions = known.keys.filter { remote[$0] == nil && (!selected($0) || trusted) }.sorted()
    }
}

extension RemoteEntry {
    /// Changed on the server since `self` was seen. An ETag counts only when both sides have one.
    fileprivate func differs(from new: RemoteEntry) -> Bool {
        size != new.size || modified != new.modified || (etag != nil && new.etag != nil && etag != new.etag)
    }
}
