import AVFoundation
import Accelerate
import MediaToolbox
import Synchronization

/// One item's decoded audio, kept for the visualizer (plan D24) and scaled by its ReplayGain (D12). An
/// `MTAudioProcessingTap` on the item's mix copies each block, mixed down to mono, into a ring buffer, and notes where in
/// the track the block starts. A reader then asks for the samples at the player's own position, so what's drawn matches
/// what's heard whatever the output's latency (Bluetooth, AirPlay): the tap decodes ahead of it. Then it scales the
/// block in place by the item's gain: unlike the mix's volume, that survives a change of output device.
///
/// The tap's callback runs on a real-time audio thread: it allocates nothing and takes no lock, only atomics. Only it
/// writes the ring; any thread may read it, and set the gain.
public final class AudioTap: Sendable {
    /// Samples kept: 2^19 (2 MB), ~2.7 s at 192 kHz and ~11 s at 44.1 kHz, more than any output decodes ahead.
    static let capacity = 1 << 19
    private nonisolated(unsafe) let ring = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
    /// Samples written since the item started, never wrapped: sample `i` lives at `ring[i & (capacity - 1)]`.
    private let written = Atomic<Int>(0)
    /// Sample `anchorIndex` is at `anchorPosition` in the track (in samples). A seek moves the anchor.
    /// ponytail: two atomics, not one pair, so a reader racing a seek may draw one frame from the wrong place.
    private let anchorIndex = Atomic<Int>(0)
    private let anchorPosition = Atomic<Int>(0)
    /// Set by the tap's prepare callback; 0 until then, or when the format isn't 32-bit float.
    private let rate = Atomic<Int>(0)
    /// The item's ReplayGain as a `Float`'s bits (`Atomic` holds no `Float`).
    private let gainBits = Atomic<UInt32>(Float(1).bitPattern)

    /// Visualizers and playing marks on screen, as SwiftUI counts them: one under a sheet, or with the screen locked,
    /// still counts. With none, the callback copies nothing (plan D24); one that appears draws flat until the tap
    /// decodes past the position again (~0.1–0.4 s).
    private static let readers = Atomic<Int>(0)

    init() {}

    /// A visualizer appeared (`true`) or went away (`false`).
    public static func reading(_ on: Bool) {
        readers.add(on ? 1 : -1, ordering: .relaxed)
    }

    deinit { ring.deallocate() }

    /// The volume the item plays at (0…1), its ReplayGain (D12); 1 by default. Heard from the next block decoded, so
    /// ~0.1–0.4 s later (the tap decodes ahead). It only attenuates, as the mix's volume did.
    var gain: Float {
        get { Float(bitPattern: gainBits.load(ordering: .relaxed)) }
        set { gainBits.store(min(1, max(0, newValue)).bitPattern, ordering: .relaxed) }
    }

    /// A new tap for an item's mix input parameters, or nil if Media Toolbox refuses one.
    static func processor() -> MTAudioProcessingTap? {
        let storage = Unmanaged.passRetained(AudioTap()).toOpaque()
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: storage,
            init: { _, clientInfo, tapStorageOut in tapStorageOut.pointee = clientInfo },
            finalize: { Unmanaged<AudioTap>.fromOpaque(MTAudioProcessingTapGetStorage($0)).release() },
            prepare: { tap, _, format in AudioTap.of(tap).prepare(format.pointee) },
            unprepare: nil,
            process: { tap, frames, _, buffers, framesOut, flagsOut in
                var range = CMTimeRange()
                guard MTAudioProcessingTapGetSourceAudio(tap, frames, buffers, flagsOut, &range, framesOut) == noErr
                else { return }
                let audio = AudioTap.of(tap)
                let list = UnsafeMutableAudioBufferListPointer(buffers)
                audio.write(list, frames: framesOut.pointee, at: range.start)
                audio.attenuate(list, frames: framesOut.pointee)
            })
        var tap: MTAudioProcessingTap?
        guard
            MTAudioProcessingTapCreate(
                kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PostEffects, &tap) == noErr
        else {
            Unmanaged<AudioTap>.fromOpaque(storage).release()
            return nil
        }
        return tap
    }

    static func of(_ tap: MTAudioProcessingTap) -> AudioTap {
        Unmanaged<AudioTap>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
    }

    /// The tap on `item`'s mix, if it has one.
    @MainActor static func of(_ item: AVPlayerItem?) -> AudioTap? {
        guard let tap = item?.audioMix?.inputParameters.first?.audioTapProcessor else { return nil }
        return of(tap)
    }

    func prepare(_ format: AudioStreamBasicDescription) {
        let float = format.mFormatFlags & kAudioFormatFlagIsFloat != 0 && format.mBitsPerChannel == 32
        rate.store(float ? Int(format.mSampleRate) : 0, ordering: .releasing)
    }

    /// Real-time thread: copies `frames` frames starting at `start` in the track, averaged across channels.
    func write(_ buffers: UnsafeMutableAudioBufferListPointer, frames: Int, at start: CMTime) {
        guard Self.readers.load(ordering: .relaxed) > 0 else { return }
        let rate = self.rate.load(ordering: .acquiring)
        guard rate > 0, frames > 0, start.isNumeric else { return }
        let index = written.load(ordering: .relaxed)  // this thread is the only writer
        let position = Int((start.seconds * Double(rate)).rounded())
        let expected = anchorPosition.load(ordering: .relaxed) + index - anchorIndex.load(ordering: .relaxed)
        // The first block, or a seek. Not every stray stamp: a block's time can be off its frame count by several ms
        // (±7 ms seen on an iPhone after the screen was locked), and re-anchoring on each would leave nothing to read
        // before the anchor. Off by up to 20 ms, the drawing is still in time.
        if abs(position - expected) > rate / 50 {
            anchorIndex.store(index, ordering: .relaxed)
            anchorPosition.store(position, ordering: .relaxed)
        }
        // Interleaved or not: each buffer holds `mNumberChannels` channels, frame after frame.
        var channels = 0
        for buffer in buffers { channels += Int(buffer.mNumberChannels) }
        guard channels > 0 else { return }
        var scale = 1 / Float(channels)
        // vDSP, not a Swift loop: optimized even in a debug build, where the loop cost ~8% of real time on an iPhone.
        // At most two runs: up to the ring's end, then from its start.
        var done = 0
        while done < frames {
            let at = (index + done) & (Self.capacity - 1)
            let count = min(frames - done, Self.capacity - at)
            let out = ring + at
            vDSP_vclr(out, 1, vDSP_Length(count))
            for buffer in buffers {
                guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
                let stride = Int(buffer.mNumberChannels)
                for channel in 0..<stride {
                    vDSP_vsma(data + done * stride + channel, stride, &scale, out, 1, out, 1, vDSP_Length(count))
                }
            }
            done += count
        }
        written.store(index + frames, ordering: .releasing)
    }

    /// Real-time thread: scales `frames` frames in place by `gain`, after `write`, so the visualizer draws the track's
    /// own level whatever its gain.
    /// ponytail: only a 32-bit float format is scaled (what the player has always given the tap); another plays at full
    /// volume. Upgrade: convert in `prepare`, or fall back to the mix's volume when `prepare` sees another format.
    func attenuate(_ buffers: UnsafeMutableAudioBufferListPointer, frames: Int) {
        var gain = self.gain
        guard gain < 1, rate.load(ordering: .relaxed) > 0 else { return }
        for buffer in buffers {
            guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
            vDSP_vsmul(data, 1, &gain, data, 1, vDSP_Length(frames * Int(buffer.mNumberChannels)))
        }
    }

    /// The `count` samples that end at `time` in the track, or nil when they aren't decoded yet (or no longer kept).
    public func samples(endingAt time: TimeInterval, count: Int) -> [Float]? {
        let end = written.load(ordering: .acquiring)
        let rate = self.rate.load(ordering: .relaxed)
        guard rate > 0, count <= Self.capacity / 2 else { return nil }
        let anchor = anchorIndex.load(ordering: .relaxed)
        let last = anchor + Int(time * Double(rate)) - anchorPosition.load(ordering: .relaxed)
        let first = last - count
        // Nothing from before the anchor: it's another place in the track (before a seek), or another time (before the
        // tap paused with no reader). Half the ring is kept back, so the writer never reaches what's being copied.
        guard first >= max(anchor, end - Self.capacity / 2), last <= end else { return nil }
        let mask = Self.capacity - 1
        return (first..<last).map { ring[$0 & mask] }
    }

    /// The playing format's sample rate, in Hz; 0 until known, or when it isn't 32-bit float.
    public var sampleRate: Int { rate.load(ordering: .relaxed) }

    /// The oscilloscope's trace at `time`: `duration` seconds of samples starting where the wave first rises through
    /// zero, within the `duration` before them, so a steady tone stands still instead of sliding (a scope's trigger);
    /// nil as `samples`.
    public func trace(endingAt time: TimeInterval, duration: TimeInterval) -> ArraySlice<Float>? {
        let count = Int(duration * Double(rate.load(ordering: .relaxed)))
        guard count > 0 else { return nil }
        return samples(endingAt: time, count: 2 * count).map { Self.triggered($0, count: count) }
    }

    /// `count` samples of `samples` (twice as many) from the first rise through zero in their first half, or the last
    /// `count` when there's none (silence, a low tone).
    static func triggered(_ samples: [Float], count: Int) -> ArraySlice<Float> {
        let start = (1...count).first { samples[$0 - 1] < 0 && samples[$0] >= 0 } ?? count
        return samples[start..<start + count]
    }
}
