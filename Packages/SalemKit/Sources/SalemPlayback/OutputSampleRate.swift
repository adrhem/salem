#if os(macOS)
    import CoreAudio
#endif

/// Bit-perfect on the Mac (plan D30): iOS follows each file's sample rate, but macOS keeps the output device at its
/// own and resamples whatever plays. So the device is set to each track's rate when it can take it. A change of rate
/// between tracks costs a gap; tracks at the same rate, as an album's are, change nothing.
public enum OutputSampleRate {
    /// The rate to set the device to for a track at `rate` Hz: the track's own when one of the device's `available`
    /// ranges holds it; nil otherwise, leaving the device as it is (the system resamples).
    public static func choice(for rate: Double, available: [ClosedRange<Double>]) -> Double? {
        rate > 0 && available.contains { $0.contains(rate) } ? rate : nil
    }

    #if os(macOS)
        /// Sets `device` (the system's output when nil) to `rate` when it can take it and isn't at it already. Returns
        /// whether it changed.
        @discardableResult
        public static func match(_ rate: Double, on device: OutputDevice?) -> Bool {
            var device = device.map { AudioDeviceID($0.object) } ?? 0
            var current = Float64(0)
            guard
                device != 0
                    || read(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, &device),
                read(device, kAudioDevicePropertyNominalSampleRate, &current), current != rate
            else { return false }
            var address = Self.address(kAudioDevicePropertyAvailableNominalSampleRates)
            var size: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr else { return false }
            var ranges = [AudioValueRange](
                repeating: AudioValueRange(), count: Int(size) / MemoryLayout<AudioValueRange>.size)
            guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &ranges) == noErr,
                var target = choice(for: rate, available: ranges.map { $0.mMinimum...$0.mMaximum })
            else { return false }
            address = Self.address(kAudioDevicePropertyNominalSampleRate)
            return AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<Float64>.size), &target)
                == noErr
        }

        static func read<Value: BitwiseCopyable>(
            _ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ value: inout Value
        ) -> Bool {
            var address = address(selector)
            var size = UInt32(MemoryLayout<Value>.size)
            return withUnsafeMutableBytes(of: &value) { bytes in
                AudioObjectGetPropertyData(object, &address, 0, nil, &size, bytes.baseAddress!) == noErr
            }
        }

        static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
            AudioObjectPropertyAddress(
                mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        }
    #endif
}
