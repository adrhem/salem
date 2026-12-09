import SalemPlayback
import Testing

struct OutputSampleRateTests {
    /// A typical USB DAC: a list of fixed rates, each a range of one.
    let dac: [ClosedRange<Double>] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000].map { $0...$0 }

    @Test func takesTheTracksRateWhenTheDeviceHasIt() {
        #expect(OutputSampleRate.choice(for: 96_000, available: dac) == 96_000)
        #expect(OutputSampleRate.choice(for: 44_100, available: [8_000...192_000]) == 44_100)
    }

    @Test func leavesTheDeviceAloneOtherwise() {
        #expect(OutputSampleRate.choice(for: 352_800, available: dac) == nil)
        #expect(OutputSampleRate.choice(for: 0, available: [0...192_000]) == nil)  // unknown until downloaded
    }

    /// Music goes to the device picked while it's connected, and to the system's output otherwise (plan D30).
    @Test func routesToTheDevicePickedOnlyWhileItsConnected() {
        let speakers = OutputDevice(id: "speakers", name: "MacBook Pro Speakers", object: 1)
        let dac = OutputDevice(id: "dac", name: "FiiO K11", object: 2)
        #expect(OutputDevice.route("dac", among: [speakers, dac]) == dac)
        #expect(OutputDevice.route("dac", among: [speakers]) == nil)  // unplugged
        #expect(OutputDevice.route(nil, among: [speakers, dac]) == nil)  // System Default
    }
}
