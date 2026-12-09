import AVFoundation
import Testing

@testable import SalemPlayback

/// The real engine, muted, on two short generated files: the queue must advance once per track and then end. Serialized:
/// the tap's tests share its count of readers, which is global.
@MainActor @Suite(.serialized)
struct AVQueuePlayerEngineTests {
    @Test func advancesFromCurrentItemThenEnds() async throws {
        let first = try silence(named: "first")
        let second = try silence(named: "second")
        let engine = AVQueuePlayerEngine()
        engine.player.isMuted = true
        var upcoming: [URL] = [second]
        var events: [PlaybackEvent] = []
        engine.upcoming = { upcoming.isEmpty ? nil : (upcoming.removeFirst(), 1) }
        engine.onEvent = { if [.advanced, .ended].contains($0) { events.append($0) } }

        engine.load(first, volume: 1, at: 0)
        engine.play()
        for _ in 0..<100 where events.count < 2 {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(events == [.advanced, .ended])
    }

    /// Both tracks are gone before the engine hears of the first change, as when a very short track ends while the
    /// main actor is busy: the advance to the second one still happened, so it's reported before the end.
    @Test func anAdvanceHeardLateIsStillReported() async throws {
        let engine = AVQueuePlayerEngine()
        var upcoming: [URL] = [try silence(named: "second")]
        var events: [PlaybackEvent] = []
        engine.upcoming = { upcoming.isEmpty ? nil : (upcoming.removeFirst(), 1) }
        engine.onEvent = { if [.advanced, .ended].contains($0) { events.append($0) } }

        engine.load(try silence(named: "first"), volume: 1, at: 0)
        engine.player.advanceToNextItem()  // both at once: the KVO callbacks run after this
        engine.player.advanceToNextItem()
        for _ in 0..<100 where events.count < 2 {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(events == [.advanced, .ended])
    }

    #if os(macOS)
        /// The output device picked goes away mid-track (plan D30): the track waits paused at its second, on the
        /// system's output, instead of being skipped as a damaged file is.
        @Test(.enabled(if: VanishingOutput.defaultOutput() != nil))
        func losingTheOutputPausesTheTrackInsteadOfSkippingIt() async throws {
            let output = try #require(VanishingOutput())
            try await Task.sleep(for: .seconds(1))  // a new device takes a moment to start
            let engine = AVQueuePlayerEngine()
            let next = try silence(named: "next", frames: 441_000)
            var events: [PlaybackEvent] = []
            engine.upcoming = { (next, 1) }
            engine.onEvent = { if [.advanced, .ended, .failed].contains($0) { events.append($0) } }
            engine.outputDevice = output.uid
            engine.load(try silence(named: "playing", frames: 441_000), volume: 1, at: 0)
            engine.play()
            try await Task.sleep(for: .seconds(1))
            output.remove()
            for _ in 0..<40 where engine.outputDevice != nil {
                try await Task.sleep(for: .milliseconds(50))
            }
            try await Task.sleep(for: .milliseconds(300))  // any event still on its way
            #expect(engine.outputDevice == nil)
            #expect(events.isEmpty)
            #expect(!engine.isPlaying)
            #expect(engine.elapsed > 0.5)
        }
    #endif

    /// A file that isn't audio: reported as failed, then skipped as if it had ended.
    @Test func reportsAFileThatCantBePlayedThenMovesOn() async throws {
        let broken = URL.temporaryDirectory.appending(path: "broken-\(UUID().uuidString).m4a")
        try Data("not audio".utf8).write(to: broken)
        let engine = AVQueuePlayerEngine()
        engine.player.isMuted = true
        var upcoming: [URL] = [try silence(named: "after")]
        var events: [PlaybackEvent] = []
        engine.upcoming = { upcoming.isEmpty ? nil : (upcoming.removeFirst(), 1) }
        engine.onEvent = { if [.advanced, .ended, .failed].contains($0) { events.append($0) } }

        engine.load(broken, volume: 1, at: 0)
        engine.play()
        for _ in 0..<100 where events.count < 3 {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(events == [.failed, .advanced, .ended])
    }

    /// The mix's tap lowers what's decoded from track 1, where Salem's files keep their audio. Read through an asset
    /// reader, which applies the mix as the player does, on a constant level that ALAC keeps exactly.
    @Test func attenuatesTheAudioTrack() async throws {
        let url = try silence(named: "level", level: 0.5)
        let samples = try await read(url, mix: try #require(AVQueuePlayerEngine.item(url, volume: 0.5).audioMix))
        #expect(samples.count == 8_820)
        #expect(samples.allSatisfy { abs($0 - 0.25) < 0.001 })
    }

    /// The gain lives in the tap alone (D12): changed after the mix was made, as `setVolume` does, it's the only
    /// attenuation heard (a volume left on the mix would give 0.05).
    @Test func theTapsGainIsTheOnlyAttenuation() async throws {
        let url = try silence(named: "gain", level: 0.5)
        let item = AVQueuePlayerEngine.item(url, volume: 0.5)
        try #require(AudioTap.of(item)).gain = 0.2
        let samples = try await read(url, mix: try #require(item.audioMix))
        #expect(samples.count == 8_820)
        #expect(samples.allSatisfy { abs($0 - 0.1) < 0.001 })
    }

    /// The tap keeps what was decoded, at its place in the track (D24): the samples ending at 0.1 s are there, those
    /// past the end aren't.
    @Test func tapKeepsTheSamplesByTime() async throws {
        AudioTap.reading(true)  // as a visualizer on screen
        defer { AudioTap.reading(false) }
        let url = try silence(named: "tap", level: 0.5)
        let item = AVQueuePlayerEngine.item(url, volume: 1)
        _ = try await read(url, mix: try #require(item.audioMix))
        let tap = try #require(AudioTap.of(item))
        let samples = try #require(tap.samples(endingAt: 0.1, count: 1_024))
        #expect(samples.count == 1_024)
        #expect(samples.allSatisfy { abs($0 - 0.5) < 0.001 })
        #expect(tap.samples(endingAt: 0.3, count: 1_024) == nil)
    }

    /// The oscilloscope's trace starts where the wave rises through zero, so a steady tone stands still: read 37
    /// samples later (a period is 100), it's the same trace. Silence, with no rise, gives the latest samples.
    @Test func traceStartsOnARisingZero() {
        let wave = (0..<2_100).map { sin(2 * Float.pi * Float($0) / 100 + 1) }
        let first = AudioTap.triggered(Array(wave[0..<2_048]), count: 1_024)
        let later = AudioTap.triggered(Array(wave[37..<2_085]), count: 1_024)
        #expect(first.first.map { abs($0) < 0.07 } == true)
        #expect(zip(first, later).allSatisfy { abs($0 - $1) < 0.001 })
        #expect(AudioTap.triggered([Float](repeating: 0, count: 2_048), count: 1_024).startIndex == 1_024)
    }

    /// The tap mixes interleaved stereo down to mono, and a block that doesn't fit before the ring's end goes on at its
    /// start: 600 blocks of 1,000 frames (more than the ring's 2^19), each frame's mono worth its own index, come back
    /// in order across the wrap. The player's blocks split like this after a seek.
    @Test func tapWrapsAcrossTheRingsEnd() {
        AudioTap.reading(true)
        defer { AudioTap.reading(false) }
        let tap = stereoTap()
        for start in stride(from: 0, to: 600_000, by: 1_000) { feed(tap, at: start) }
        let wrap = AudioTap.capacity
        #expect(
            tap.samples(endingAt: Double(wrap + 500) / 1_024, count: 1_000)
                == (wrap - 500..<wrap + 500).map(Float.init))
    }

    /// With no reader the tap skips what's decoded; when one comes back, it starts again from there, and what it kept
    /// from before isn't passed off as the samples just before: those are missing until decoded.
    @Test func tapGivesNothingFromBeforeAPause() {
        let tap = stereoTap()
        AudioTap.reading(true)
        for start in stride(from: 0, to: 10_000, by: 1_000) { feed(tap, at: start) }
        AudioTap.reading(false)
        for start in stride(from: 10_000, to: 60_000, by: 1_000) { feed(tap, at: start) }  // skipped
        AudioTap.reading(true)
        defer { AudioTap.reading(false) }
        for start in stride(from: 60_000, to: 62_000, by: 1_000) { feed(tap, at: start) }
        #expect(tap.samples(endingAt: 60_500.0 / 1_024, count: 1_000) == nil)  // starts at 59,500: not kept
        #expect(tap.samples(endingAt: 61_500.0 / 1_024, count: 1_000) == (60_500..<61_500).map(Float.init))
    }

    /// Block times off their frame count by a few ms, as an iPhone's can be, don't move the anchor: the samples just
    /// decoded stay readable. Here ±8 samples at 1,024 Hz (~8 ms), alternating.
    @Test func tapIgnoresStrayBlockTimes() {
        AudioTap.reading(true)
        defer { AudioTap.reading(false) }
        let tap = stereoTap()
        for (block, start) in stride(from: 0, to: 10_000, by: 1_000).enumerated() {
            feed(tap, at: start, stampedAt: start + (block == 0 ? 0 : block.isMultiple(of: 2) ? 8 : -8))
        }
        #expect(tap.samples(endingAt: 9_500.0 / 1_024, count: 1_000) == (8_500..<9_500).map(Float.init))
    }

    /// A tap prepared for interleaved stereo at 1,024 Hz, as the player's would be.
    func stereoTap() -> AudioTap {
        let tap = AudioTap()
        tap.prepare(
            AudioStreamBasicDescription(
                mSampleRate: 1_024, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsFloat,
                mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32,
                mReserved: 0))
        return tap
    }

    /// Writes 1,000 frames that start at `start` in the track, each one's mono worth its own position, in a block
    /// stamped with `stamp` (by default, `start`).
    func feed(_ tap: AudioTap, at start: Int, stampedAt stamp: Int? = nil) {
        var block = [Float](repeating: 0, count: 2_000)
        for frame in 0..<1_000 { block[2 * frame] = Float(2 * (start + frame)) }  // right channel: 0
        block.withUnsafeMutableBytes { bytes in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress))
            withUnsafeMutablePointer(to: &list) {
                tap.write(
                    UnsafeMutableAudioBufferListPointer($0), frames: 1_000,
                    at: CMTime(value: CMTimeValue(stamp ?? start), timescale: 1_024))
            }
        }
    }

    /// Decodes `url` through an asset reader, which applies a mix (volume and tap) as the player does.
    func read(_ url: URL, mix: AVAudioMix) async throws -> [Float] {
        let asset = AVURLAsset(url: url)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderAudioMixOutput(
            audioTracks: try await asset.loadTracks(withMediaType: .audio),
            audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
            ])
        output.audioMix = mix
        let provider = reader.outputProvider(for: output)
        try reader.start()
        var samples: [Float] = []
        while let buffer = try await provider.next() {
            let data = try buffer.withUnsafeSampleBuffer { try $0.dataBuffer?.dataBytes() } ?? Data()
            samples += data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        }
        // A reader that failed ends like one that finished (as in RemuxVerifier).
        if reader.status == .failed { throw reader.error ?? CancellationError() }
        return samples
    }

    /// `frames` of ALAC at 44.1 kHz (0.2 s by default) at a constant `level` (silence by default) in a temporary .m4a.
    func silence(named name: String, level: Float = 0, frames: AVAudioFrameCount = 8_820) throws -> URL {
        let url = URL.temporaryDirectory.appending(path: "\(name)-\(UUID().uuidString).m4a")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatAppleLossless, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1,
            AVEncoderBitDepthHintKey: 16,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        if let samples = buffer.floatChannelData?[0] { samples.update(repeating: level, count: Int(frames)) }
        try file.write(from: buffer)
        return url
    }
}

#if os(macOS)
    /// A private aggregate device over the default output: an output device a test can make go away. Only this process
    /// sees it, so it never shows in the system's lists.
    struct VanishingOutput {
        let uid = "salem.test.\(UUID().uuidString)"
        private var device = AudioObjectID(0)

        init?() {
            guard let output = Self.defaultOutput() else { return nil }
            let description: [String: Any] = [
                kAudioAggregateDeviceNameKey: "Salem Test", kAudioAggregateDeviceUIDKey: uid,
                kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: output]],
                kAudioAggregateDeviceIsPrivateKey: 1,
            ]
            guard AudioHardwareCreateAggregateDevice(description as CFDictionary, &device) == noErr else { return nil }
        }

        func remove() { AudioHardwareDestroyAggregateDevice(device) }

        /// The default output's UID; nil where there's none (a CI runner).
        static func defaultOutput() -> String? {
            var device = AudioObjectID(0)
            var uid: Unmanaged<CFString>?
            guard
                OutputSampleRate.read(
                    AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, &device),
                device != 0, OutputSampleRate.read(device, kAudioDevicePropertyDeviceUID, &uid)
            else { return nil }
            return uid?.takeRetainedValue() as String?
        }
    }
#endif
