import CryptoKit
import Foundation
import Synchronization

/// File downloads through a delegate-based `URLSession`. Built on a background configuration (in the app), they go on
/// while the app is suspended, and finish even after the system ended it (plan D7, D8.8).
///
/// Each download has a key that names one version of one file. Every finished download is first moved into
/// `staging` under its key, so one that finished while the app was gone is picked up by the next `download` with that
/// key, without downloading it again. One still running from before is waited for instead of started twice.
///
/// ponytail: a sync hands every planned file to the session at once, and the system schedules them. If a session with
/// thousands of tasks turns out sluggish on a phone, hand them over in batches. A cancelled `download` leaves its task
/// running: the file lands in staging for the next sync, and staged files nobody picks up are deleted after 7 days.
public final class DownloadSession: Sendable {
    package let session: URLSession
    let delegate: Delegate

    /// - Parameters:
    ///   - configuration: `.background(withIdentifier:)` in the app, created once, at launch, so the system can deliver
    ///     what finished while the app was gone; an ephemeral one in tests.
    ///   - staging: where finished downloads wait to be picked up, on the same volume as the library.
    public init(configuration: URLSessionConfiguration, staging: URL) {
        delegate = Delegate(staging: staging)
        session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        delegate.removeStale(olderThan: .now.addingTimeInterval(-7 * 24 * 3600))
    }

    /// Where a download under `key` is staged, and the folder they wait in: for tests of the backends.
    package func stagedURL(for key: String) -> URL { delegate.stagedURL(for: key) }
    package var staging: URL { delegate.staging }

    /// Runs `handler` on the main thread once the system has delivered every event of a background launch: pass it
    /// the completion handler of `application(_:handleEventsForBackgroundURLSession:completionHandler:)`.
    public func onEventsDelivered(_ handler: @escaping @Sendable () -> Void) {
        delegate.state.withLock { $0.eventsDelivered = handler }
    }

    /// Downloads `request` to `local`, replacing anything there. `key` names this version of the file: one already
    /// downloaded under it is used at once, and one still downloading is waited for. A status other than 200 throws
    /// `HTTPError.status`.
    public func download(_ request: URLRequest, key: String, to local: URL) async throws {
        let running = await runningAtStart()
        let staged = delegate.stagedURL(for: key)
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                enum Next { case ready, cancelled, wait, start }
                let next = delegate.state.withLock { state -> Next in
                    if FileManager.default.fileExists(atPath: staged.path) { return .ready }
                    if Task.isCancelled { return .cancelled }
                    state.waiting[key, default: [:]][id] = continuation
                    if state.started.contains(key) || (running.contains(key) && !state.completed.contains(key)) {
                        return .wait
                    }
                    state.started.insert(key)
                    return .start
                }
                switch next {
                case .ready: continuation.resume()
                case .cancelled: continuation.resume(throwing: CancellationError())
                case .wait: break
                case .start:
                    let task = session.downloadTask(with: request)
                    task.taskDescription = key
                    task.resume()
                }
            }
        } onCancel: {
            delegate.state.withLock { $0.waiting[key]?.removeValue(forKey: id) }?
                .resume(throwing: CancellationError())
        }
        try? FileManager.default.removeItem(at: local)
        // Another `download` waiting on the same key may have taken it first: that one throws, and is tried again.
        try FileManager.default.moveItem(at: staged, to: local)
    }

    /// Cancels the downloads whose key starts with `prefix` (keys start with the file's address); whoever waits for
    /// one gets the error.
    public func cancel(under prefix: String) async {
        for task in await session.allTasks where task.taskDescription?.hasPrefix(prefix) == true { task.cancel() }
    }

    /// The keys of the downloads that were running when this process first asked: started before a relaunch.
    private func runningAtStart() async -> Set<String> {
        if let running = delegate.state.withLock({ $0.running }) { return running }
        let tasks = await session.allTasks.filter { $0.state == .running || $0.state == .suspended }
        let keys = Set(tasks.compactMap(\.taskDescription))
        return delegate.state.withLock { state in
            if state.running == nil { state.running = keys }
            return state.running ?? keys
        }
    }

    final class Delegate: NSObject, URLSessionDownloadDelegate, Sendable {
        struct State {
            /// Who waits for each key, by waiter.
            var waiting: [String: [UUID: CheckedContinuation<Void, any Error>]] = [:]
            /// Keys downloading when first asked (`runningAtStart`); nil until then.
            var running: Set<String>?
            /// Keys whose task ended in this process, whatever the outcome.
            var completed: Set<String> = []
            /// Keys whose task this process started and that haven't ended: a `download` cancelled meanwhile (out of
            /// background time) leaves its task running, and the next one waits for it instead of starting another.
            var started: Set<String> = []
            /// Why a finished task's file wasn't staged, by task: a status other than 200, or the move failed.
            var failures: [Int: any Error] = [:]
            var eventsDelivered: (@Sendable () -> Void)?
        }

        let staging: URL
        let state = Mutex(State())

        init(staging: URL) {
            self.staging = staging
        }

        func stagedURL(for key: String) -> URL {
            staging.appending(path: SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined())
        }

        func removeStale(olderThan date: Date) {
            let files =
                (try? FileManager.default.contentsOfDirectory(
                    at: staging, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            for file in files {
                let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate
                if let modified, modified < date { try? FileManager.default.removeItem(at: file) }
            }
        }

        /// The file must be moved before this returns: the system deletes it afterwards.
        func urlSession(
            _ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL
        ) {
            guard let key = downloadTask.taskDescription else { return }
            let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
            do {
                guard status == 200 else { throw HTTPError.status(status) }  // an error page isn't the file
                let staged = stagedURL(for: key)
                try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
                try? FileManager.default.removeItem(at: staged)
                try FileManager.default.moveItem(at: location, to: staged)
            } catch {
                state.withLock { $0.failures[downloadTask.taskIdentifier] = error }
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            guard let key = task.taskDescription else { return }
            let (waiters, failure) = state.withLock { state in
                state.completed.insert(key)
                state.started.remove(key)
                let failure = state.failures.removeValue(forKey: task.taskIdentifier)
                return (state.waiting.removeValue(forKey: key) ?? [:], error ?? failure)
            }
            for waiter in waiters.values {
                if let failure { waiter.resume(throwing: failure) } else { waiter.resume() }
            }
        }

        func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
            let handler = state.withLock { state in
                defer { state.eventsDelivered = nil }
                return state.eventsDelivered
            }
            DispatchQueue.main.async { handler?() }
        }
    }
}
