// D2 spike (throwaway): writes the FLAC test files into the folder given as the only argument.
//
//   tones/<format>/1.flac, 2.flac  one continuous 440 Hz sine split in two files (criteria 1 and 3).
//                                  It fades in and out only at the very start and end, so the only possible
//                                  click is a gap between the files.
//   seek/position-61min.flac       61 minutes whose samples encode their own position (criterion 2):
//                                  left = fraction of the current second (0..<1), right = whole second / 4096.
//                                  Both survive resampling, so the spike can read where a seek really landed.
//
// PCM is written with AVAudioFile, then encoded with afconvert, which writes no SEEKTABLE.
// Run with `make spike-media`.

import AVFoundation

let output = URL(filePath: CommandLine.arguments[1])

func writeFLAC(_ url: URL, rate: Double, bits: Int, frames: Int, sample: (Int) -> (Float, Float)) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let pcm = url.deletingPathExtension().appendingPathExtension("caf")
    let settings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 2,
        AVLinearPCMBitDepthKey: bits, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
    ]
    let file = try AVAudioFile(forWriting: pcm, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
    let chunk = 1 << 16
    let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(chunk))!
    let left = buffer.floatChannelData![0]
    let right = buffer.floatChannelData![1]
    for start in stride(from: 0, to: frames, by: chunk) {
        let count = min(chunk, frames - start)
        for i in 0..<count {
            (left[i], right[i]) = sample(start + i)
        }
        buffer.frameLength = AVAudioFrameCount(count)
        try file.write(from: buffer)
    }
    file.close()

    let afconvert = try Process.run(
        URL(filePath: "/usr/bin/afconvert"), arguments: ["-f", "flac", "-d", "flac", pcm.path, url.path])
    afconvert.waitUntilExit()
    guard afconvert.terminationStatus == 0 else { fatalError("afconvert failed for \(url.path)") }
    try FileManager.default.removeItem(at: pcm)
    print("wrote \(url.path)")
}

// Criteria 1 and 3: one sine across two files, per format.
for (name, rate, bits) in [("44k-16bit", 44_100.0, 16), ("96k-24bit", 96_000.0, 24), ("192k-24bit", 192_000.0, 24)] {
    let total = Int(rate * 20)
    let split = Int(rate * 10.0123)  // mid-cycle, far from a zero crossing: a gap or overlap would click
    let fade = Int(rate * 0.05)
    func sine(_ n: Int) -> (Float, Float) {
        let envelope = Float(min(1, Double(min(n, total - n)) / Double(fade)))
        let value = 0.3 * envelope * Float(sin(2 * Double.pi * 440 * Double(n) / rate))
        return (value, value)
    }
    let folder = output.appending(path: "tones/\(name)")
    try writeFLAC(folder.appending(path: "1.flac"), rate: rate, bits: bits, frames: split, sample: sine)
    try writeFLAC(folder.appending(path: "2.flac"), rate: rate, bits: bits, frames: total - split) { sine(split + $0) }
}

// Criterion 2: a long file that tells where it is.
let rate = 44_100
try writeFLAC(output.appending(path: "seek/position-61min.flac"), rate: Double(rate), bits: 16, frames: rate * 61 * 60)
{
    (Float($0 % rate) / Float(rate), Float($0 / rate) / 4096)
}
