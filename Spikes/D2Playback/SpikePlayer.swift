import AVFoundation
import Observation

/// AVQueuePlayer the way plan D2 uses it: the real queue lives here, the player only ever holds the current item
/// and the next one. Every event that matters for the spike goes to an on-screen log and `Documents/spike-log.txt`.
@MainActor @Observable final class SpikePlayer {
    private(set) var folders: [URL] = []
    private(set) var nowPlaying = "Nothing"
    private(set) var log: [String] = []
    private(set) var seekReport = ""
    private(set) var isPlaying = false

    @ObservationIgnored private let player = AVQueuePlayer()
    @ObservationIgnored private var queue: [URL] = []
    @ObservationIgnored private var index = 0
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    @ObservationIgnored private var tokens: [any NSObjectProtocol] = []
    @ObservationIgnored private var lastHeartbeat: ContinuousClock.Instant?
    @ObservationIgnored private let documents = URL.documentsDirectory
    @ObservationIgnored private lazy var logFile = documents.appending(path: "spike-log.txt")

    init() {
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback)
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            write("audio session error: \(error)")
        }
        observe()
        reload()
        write("launched")
    }

    // MARK: Library

    func reload() {
        let files =
            FileManager.default.enumerator(at: documents, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }
            .filter { ["flac", "m4a"].contains($0.pathExtension.lowercased()) } ?? []
        folders = Set(files.map { $0.deletingLastPathComponent() }).sorted { $0.path < $1.path }
    }

    func name(of folder: URL) -> String {
        folder.path.replacing(documents.path + "/", with: "")
    }

    // MARK: Playback

    /// Plays a folder in file-name order, repeating it forever (criteria 1, 3 and 4).
    func play(_ folder: URL) {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        queue = files.filter { ["flac", "m4a"].contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !queue.isEmpty else { return }
        index = 0
        player.removeAllItems()
        player.insert(item(queue[0]), after: nil)
        enqueueNext()
        player.isMuted = false
        player.play()
        write("play folder \(name(of: folder)) (\(queue.count) tracks, repeat all)")
    }

    func togglePlayPause() {
        player.timeControlStatus == .paused ? player.play() : player.pause()
    }

    func skip() {
        guard !queue.isEmpty else { return }
        player.advanceToNextItem()
        advanced()
    }

    /// Jumps to 10 s before the end of the current track, to hear the transition (criterion 3).
    func nearEnd() {
        guard let item = player.currentItem, item.duration.isNumeric else { return }
        let target = max(0, item.duration.seconds - 10)
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        write("seek to \(format(target)) (10 s before the end)")
    }

    private func item(_ url: URL) -> AVPlayerItem {
        let item = AVPlayerItem(url: url)
        tokens.append(
            NotificationCenter.default.addObserver(
                forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main
            ) { [weak self] _ in MainActor.assumeIsolated { self?.advanced() } })
        return item
    }

    /// Called when the current item finished or was skipped: the next one is current, so queue the one after.
    private func advanced() {
        index = (index + 1) % queue.count
        enqueueNext()
    }

    private func enqueueNext() {
        let next = item(queue[(index + 1) % queue.count])
        player.insert(next, after: player.items().last)
        nowPlaying = queue[index].lastPathComponent
        let url = queue[index]
        Task { await self.describe(url) }
    }

    /// Logs the format of a track as AVFoundation sees it (criterion 1).
    private func describe(_ url: URL) async {
        do {
            let asset = AVURLAsset(url: url)
            let duration = try await asset.load(.duration).seconds
            guard let track = try await asset.loadTracks(withMediaType: .audio).first,
                let description = try await track.load(.formatDescriptions).first,
                let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee
            else { return write("now: \(url.lastPathComponent): no audio track") }
            let codec = String(fourCC: asbd.mFormatID)
            write(
                "now: \(url.lastPathComponent): \(codec) \(Int(asbd.mSampleRate)) Hz, flags \(asbd.mFormatFlags), "
                    + "\(asbd.mChannelsPerFrame) ch, \(format(duration))")
        } catch {
            write("now: \(url.lastPathComponent): \(error)")
        }
    }

    // MARK: Seek test (criterion 2)

    /// Runs the seek test on every `position-*` file in Documents (the plain FLAC and any control variants).
    func runSeekTest() async {
        let files = folders.flatMap {
            (try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)) ?? []
        }
        .filter { $0.lastPathComponent.hasPrefix("position-") }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !files.isEmpty else {
            seekReport = "no position-* file in Documents"
            return
        }
        var reports: [String] = []
        for file in files {
            reports.append("\(file.lastPathComponent): \(await seekTest(file))")
            seekReport = reports.joined(separator: "\n")
        }
        player.pause()
        player.isMuted = false
    }

    /// Seeks 20 times to random points and compares, a moment later, where the samples say playback is with where
    /// the player's clock says it is.
    private func seekTest(_ file: URL) async -> String {
        let asset = AVURLAsset(url: file)
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first,
            let duration = try? await asset.load(.duration).seconds
        else { return "could not load" }
        let probe = SeekProbe()
        let item = AVPlayerItem(asset: asset)
        item.audioMix = probe.audioMix(for: track)

        queue = []
        player.removeAllItems()
        player.insert(item, after: nil)
        player.isMuted = true  // the encoded position is not music
        player.play()
        nowPlaying = file.lastPathComponent
        for _ in 0..<100 where player.timeControlStatus != .playing {
            try? await Task.sleep(for: .milliseconds(50))
        }
        write("seek test \(file.lastPathComponent): \(format(duration)), 20 random seeks, muted")

        var errors: [Double] = []
        var latencies: [Duration] = []
        for attempt in 1...20 {
            let target = Double.random(in: 1..<(duration - 5))
            probe.arm(target: target)
            let start = ContinuousClock.now
            let finished = await player.seek(
                to: CMTime(seconds: target, preferredTimescale: 44_100), toleranceBefore: .zero, toleranceAfter: .zero)
            let latency = ContinuousClock.now - start
            var landing = probe.landing
            for _ in 0..<40 where landing == nil {
                try? await Task.sleep(for: .milliseconds(50))
                landing = probe.landing
            }
            guard finished, let landing else {
                write("seek \(attempt): \(format(target)) finished=\(finished), no audio from the tap")
                continue
            }
            let error = landing.content - landing.reported
            errors.append(abs(error))
            latencies.append(latency)
            write(
                "seek \(attempt): target \(format(target)); at reported \(format(landing.reported)) heard "
                    + "\(format(landing.content)), error \(milliseconds(error)), seek took "
                    + latency.formatted(.units(allowed: [.milliseconds])))
        }
        let maxError = errors.max() ?? .nan
        let verdict = errors.count == 20 && maxError <= 0.1 ? "PASS" : "FAIL"
        let report =
            "\(verdict): \(errors.count)/20 measured, max error \(milliseconds(maxError)), "
            + "max seek \(latencies.max()?.formatted(.units(allowed: [.milliseconds])) ?? "-"), "
            + "tap at \(Int(probe.sampleRate)) Hz"
        write("seek test \(file.lastPathComponent) \(report)")
        return report
    }

    // MARK: Stability log (criterion 4)

    private func observe() {
        observations.append(
            player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
                let status = ["paused", "waiting", "playing"][player.timeControlStatus.rawValue]
                let reason = player.reasonForWaitingToPlay?.rawValue ?? ""
                Task { @MainActor in
                    self?.isPlaying = status == "playing"
                    self?.write("status: \(status) \(reason)")
                }
            })
        let center = NotificationCenter.default
        for name in [
            AVPlayerItem.playbackStalledNotification, AVPlayerItem.failedToPlayToEndTimeNotification,
            AVPlayerItem.newErrorLogEntryNotification, AVAudioSession.interruptionNotification,
            AVAudioSession.routeChangeNotification, AVAudioSession.mediaServicesWereResetNotification,
        ] {
            tokens.append(
                center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                    let line = "\(note.name.rawValue) \(note.userInfo.map { "\($0)" } ?? "")"
                    MainActor.assumeIsolated { self?.write(line) }
                })
        }
        // A heartbeat proves playback kept going while the screen was locked. The observer also fires on every seek
        // and item change, so it logs at most once a minute.
        _ = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 60, preferredTimescale: 1), queue: .main) {
            [weak self] time in
            MainActor.assumeIsolated {
                guard let self, self.player.timeControlStatus == .playing,
                    self.lastHeartbeat.map({ ContinuousClock.now - $0 > .seconds(55) }) ?? true
                else { return }
                self.lastHeartbeat = .now
                self.write("heartbeat: \(self.nowPlaying) at \(self.format(time.seconds))")
            }
        }
    }

    func clearLog() {
        log = []
        try? FileManager.default.removeItem(at: logFile)
    }

    private func write(_ message: String) {
        let line = "\(Date.now.formatted(date: .omitted, time: .standard)) \(message)"
        log.append(line)
        if let handle = try? FileHandle(forWritingTo: logFile) {
            handle.seekToEndOfFile()
            handle.write(Data((line + "\n").utf8))
            try? handle.close()
        } else {
            try? Data((line + "\n").utf8).write(to: logFile)
        }
    }

    // MARK: Formatting

    private func format(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "?" }
        return String(format: "%d:%06.3f", Int(seconds) / 60, seconds.truncatingRemainder(dividingBy: 60))
    }

    private func milliseconds(_ seconds: Double) -> String {
        String(format: "%+.1f ms", seconds * 1000)
    }
}

extension String {
    fileprivate init(fourCC: FourCharCode) {
        self = String(bytes: withUnsafeBytes(of: fourCC.bigEndian, Array.init), encoding: .ascii) ?? "\(fourCC)"
    }
}
