#if os(macOS)
    import CoreAudio
#endif

/// An audio output device, as Core Audio names it (plan D30).
public struct OutputDevice: Hashable, Identifiable, Sendable {
    /// Core Audio's UID: stable across launches and reconnections, so it's what's remembered.
    public let id: String
    public let name: String
    /// Core Audio's `AudioObjectID`, valid while the device is connected.
    let object: UInt32

    public init(id: String, name: String, object: UInt32) {
        self.id = id
        self.name = name
        self.object = object
    }

    /// The device to play on: the one `chosen` while it's connected; nil (the system's output) when none is chosen or
    /// it's unplugged, until it returns.
    public static func route(_ chosen: String?, among devices: [OutputDevice]) -> OutputDevice? {
        devices.first { $0.id == chosen }
    }
}

#if os(macOS)
    /// The Mac's output devices, kept up to date as they come and go (plan D30).
    @MainActor @Observable
    public final class OutputDevices {
        public private(set) var all: [OutputDevice] = OutputDevices.read()
        @ObservationIgnored private var listener: AudioObjectPropertyListenerBlock?

        public init() {
            var address = OutputSampleRate.address(kAudioHardwarePropertyDevices)
            // Delivered on the main queue.
            let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                MainActor.assumeIsolated { self?.all = Self.read() }
            }
            if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, listener)
                == noErr
            {
                self.listener = listener
            }
        }

        isolated deinit {
            guard let listener else { return }
            var address = OutputSampleRate.address(kAudioHardwarePropertyDevices)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, listener)
        }

        /// The devices that play sound and aren't hidden (as the system's own aggregates are), by name.
        static func read() -> [OutputDevice] {
            let system = AudioObjectID(kAudioObjectSystemObject)
            var address = OutputSampleRate.address(kAudioHardwarePropertyDevices)
            var size: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return [] }
            var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
            guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
            return ids.compactMap { id -> OutputDevice? in
                var streams = AudioObjectPropertyAddress(
                    mSelector: kAudioDevicePropertyStreams, mScope: kAudioObjectPropertyScopeOutput,
                    mElement: kAudioObjectPropertyElementMain)
                var streamsSize: UInt32 = 0
                var hidden: UInt32 = 0
                var uidRef: Unmanaged<CFString>?
                var nameRef: Unmanaged<CFString>?
                // Each string is taken (released) as soon as it's read, so a later read that fails leaks nothing.
                guard AudioObjectGetPropertyDataSize(id, &streams, 0, nil, &streamsSize) == noErr, streamsSize > 0,
                    !OutputSampleRate.read(id, kAudioDevicePropertyIsHidden, &hidden) || hidden == 0,
                    OutputSampleRate.read(id, kAudioDevicePropertyDeviceUID, &uidRef),
                    let uid = uidRef?.takeRetainedValue() as String?,
                    OutputSampleRate.read(id, kAudioObjectPropertyName, &nameRef),
                    let name = nameRef?.takeRetainedValue() as String?
                else { return nil }
                return OutputDevice(id: uid, name: name, object: id)
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
    }
#endif
