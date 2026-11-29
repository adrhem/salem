import AVFoundation
import MediaToolbox
import Synchronization

/// Reads where playback really is in `position-61min.flac` (see make-spike-media.swift): an `MTAudioProcessingTap`
/// looks at the first audio buffer after a seek and decodes the position its samples carry.
final class SeekProbe: Sendable {
    struct Landing: Sendable {
        /// Where the samples say playback is, in seconds.
        var content: Double
        /// The buffer's start time as AVFoundation reports it.
        var reported: Double
    }

    private struct State {
        var target: Double?
        var landing: Landing?
        var sampleRate: Double = 0
    }

    private let state = Mutex(State())

    /// Waits for the first non-silent buffer that starts 0.3–2 s after `target`. Right after a seek the audio fades
    /// in (and older buffers may still be in flight), so the samples are read a moment later and compared with the
    /// time AVFoundation reports for them: a seek that landed off keeps that offset from then on.
    func arm(target: Double) {
        state.withLock { $0 = State(target: target, landing: nil, sampleRate: $0.sampleRate) }
    }

    var landing: Landing? { state.withLock { $0.landing } }
    var sampleRate: Double { state.withLock { $0.sampleRate } }

    /// An audio mix that runs the probe on `track`.
    func audioMix(for track: AVAssetTrack) -> AVAudioMix {
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: UnsafeMutableRawPointer(Unmanaged.passRetained(self).toOpaque()),
            init: { _, clientInfo, storage in storage.pointee = clientInfo },
            finalize: { tap in Unmanaged<SeekProbe>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release() },
            prepare: { tap, _, format in
                let probe = Unmanaged<SeekProbe>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                probe.state.withLock { $0.sampleRate = format.pointee.mSampleRate }
            },
            unprepare: nil,
            process: { tap, frames, _, buffers, framesOut, flagsOut in
                var range = CMTimeRange()
                guard MTAudioProcessingTapGetSourceAudio(tap, frames, buffers, flagsOut, &range, framesOut) == noErr,
                    framesOut.pointee > 0
                else { return }
                // Deinterleaved Float32: one buffer per channel.
                let channels = UnsafeMutableAudioBufferListPointer(buffers)
                guard channels.count >= 2,
                    let left = channels[0].mData?.assumingMemoryBound(to: Float.self),
                    let right = channels[1].mData?.assumingMemoryBound(to: Float.self)
                else { return }
                let probe = Unmanaged<SeekProbe>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                probe.record(reported: range.start.seconds, left: left[0], right: right[0])
            }
        )
        var tap: MTAudioProcessingTap?
        let status = MTAudioProcessingTapCreate(
            kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PreEffects, &tap)
        precondition(status == noErr, "MTAudioProcessingTapCreate failed: \(status)")

        let parameters = AVMutableAudioMixInputParameters(track: track)
        parameters.audioTapProcessor = tap
        let mix = AVMutableAudioMix()
        mix.inputParameters = [parameters]
        return mix
    }

    private func record(reported: Double, left: Float, right: Float) {
        state.withLock { state in
            guard let target = state.target, state.landing == nil, reported - target > 0.3, reported - target < 2,
                left != 0 || right != 0
            else { return }
            let second = (Double(right) * 4096).rounded()
            state.landing = Landing(content: second + Double(left), reported: reported)
        }
    }
}
