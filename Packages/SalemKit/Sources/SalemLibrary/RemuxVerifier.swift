import AVFoundation
import CryptoKit

/// Proves that a remuxed file plays back the original audio, bit for bit (plan D2), before it enters the library.
public enum RemuxVerifier {
    /// Decodes `remuxed` with AVFoundation, the decoder that will play it, and checks its length and its MD5:
    /// against STREAMINFO's, or against a decode of `original` when STREAMINFO's can't be used (empty, or a
    /// sample width that FLAC and Apple's decoder pack differently). Throws `FLACError.audioMismatch` otherwise.
    ///
    /// Decoding a native FLAC file pads its last frame to full size (the same flaw that breaks gapless, D2), so
    /// only as many of the original's samples as the remuxed file has are compared.
    ///
    /// `metadata` is what `FLACRemuxer.remux` returned: its `totalSamples` is the frames' sum, never 0, so a decode
    /// that stops early fails here even when the comparison is against the original.
    public static func verify(_ remuxed: URL, original: URL, metadata: FLACMetadata) async throws {
        let info = metadata.streamInfo
        let decoded = try await decode(remuxed, info)
        guard decoded.samples == info.totalSamples else { throw FLACError.audioMismatch }
        // FLAC hashes samples as signed little-endian integers, ceil(bits / 8) bytes each, right-aligned. Apple's
        // decoder writes the same bytes for 16 and 24 bits; 8-bit sign and 12- or 20-bit alignment differ.
        let hasMD5 = info.md5.contains { $0 != 0 }
        let expected =
            hasMD5 && [16, 24].contains(info.bitsPerSample)
            ? info.md5 : try await decode(original, info, limit: decoded.samples).md5
        guard decoded.md5 == expected else { throw FLACError.audioMismatch }
    }

    /// The MD5 of the decoded audio, as interleaved signed little-endian integers, and its length in samples.
    /// With `limit`, only the first `limit` samples are hashed and counted.
    static func decode(_ url: URL, _ info: FLACMetadata.StreamInfo, limit: Int = .max) async throws -> (
        md5: Data, samples: Int
    ) {
        try await withTaskExecutorPreference(decoding) { try await decodeOnCurrentExecutor(url, info, limit: limit) }
    }

    /// Where decoding runs. `AVAssetReaderOutput.Provider.next()` is async but blocks its thread until the decoder
    /// delivers; on Swift's cooperative pool (one thread per core), a few decodes at once starved it and everything
    /// stopped (seen with the tests running in parallel). Dispatch adds threads when its threads block.
    private static let decoding = DispatchQueue(label: "SalemLibrary.decoding", qos: .utility, attributes: .concurrent)

    private static func decodeOnCurrentExecutor(_ url: URL, _ info: FLACMetadata.StreamInfo, limit: Int) async throws
        -> (md5: Data, samples: Int)
    {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            throw FLACError.audioMismatch
        }
        let bytesPerSample = (info.bitsPerSample + 7) / 8
        let output = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVLinearPCMBitDepthKey: bytesPerSample * 8,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ])
        let reader = try AVAssetReader(asset: asset)
        let samples = reader.outputProvider(for: output)
        try reader.start()

        var md5 = Insecure.MD5()
        var bytes = 0
        let frameBytes = bytesPerSample * info.channels
        let maxBytes = limit == .max ? Int.max : limit * frameBytes
        while bytes < maxBytes, let buffer = try await samples.next() {
            let data = try buffer.withUnsafeSampleBuffer { try $0.dataBuffer?.dataBytes() } ?? Data()
            let used = data.prefix(maxBytes - bytes)
            md5.update(data: used)
            bytes += used.count
        }
        // A reader that failed ends like one that finished: tell them apart.
        if reader.status == .failed { throw reader.error ?? FLACError.audioMismatch }
        reader.cancelReading()
        return (Data(md5.finalize()), bytes / frameBytes)
    }
}
