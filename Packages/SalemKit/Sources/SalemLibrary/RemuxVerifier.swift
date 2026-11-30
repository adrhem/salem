import AVFoundation
import AudioToolbox
import CryptoKit

/// Proves that a remuxed file plays back the original audio, bit for bit (plan D2), before it enters the library.
public enum RemuxVerifier {
    /// Decodes `remuxed` with AVFoundation, the reader and decoder that will play it, and checks its length and its
    /// MD5: against STREAMINFO's, or against a decode of `original` through AudioToolbox when STREAMINFO's can't be
    /// used (empty, or a sample width that FLAC and Apple's decoder pack differently). Throws
    /// `FLACError.audioMismatch` otherwise.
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
        let expected: Data
        if hasMD5 && [16, 24].contains(info.bitsPerSample) {
            expected = info.md5
        } else {
            // Off Swift's cooperative pool, like `decode`: a whole file's decode would hold one of its few threads.
            let samples = decoded.samples
            expected = try await withTaskExecutorPreference(decoding) {
                try decodeWithAudioToolbox(original, info, limit: samples).md5
            }
        }
        guard decoded.md5 == expected else { throw FLACError.audioMismatch }
    }

    /// The MD5 of the decoded audio, as interleaved signed little-endian integers, and its length in samples.
    static func decode(_ url: URL, _ info: FLACMetadata.StreamInfo) async throws -> (md5: Data, samples: Int) {
        try await withTaskExecutorPreference(decoding) { try await decodeOnCurrentExecutor(url, info) }
    }

    /// The same as `decode`, through AudioToolbox's file reader instead of AVFoundation's: for the original FLAC.
    /// AVFoundation can't open a FLAC whose STREAMINFO doesn't give its length (an encoder writing to a pipe can't go
    /// back to fill it in), and a second reader checks the first. Synchronous: it blocks only while decoding.
    static func decodeWithAudioToolbox(_ url: URL, _ info: FLACMetadata.StreamInfo, limit: Int = .max) throws -> (
        md5: Data, samples: Int
    ) {
        var opened: ExtAudioFileRef?
        guard ExtAudioFileOpenURL(url as CFURL, &opened) == noErr, let file = opened else {
            throw FLACError.audioMismatch
        }
        defer { ExtAudioFileDispose(file) }
        // The same samples `decode` hashes: interleaved signed little-endian integers, ceil(bits / 8) bytes each.
        let bytesPerSample = (info.bitsPerSample + 7) / 8
        let frameBytes = bytesPerSample * info.channels
        var format = AudioStreamBasicDescription(
            mSampleRate: Double(info.sampleRate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(frameBytes), mFramesPerPacket: 1, mBytesPerFrame: UInt32(frameBytes),
            mChannelsPerFrame: UInt32(info.channels), mBitsPerChannel: UInt32(bytesPerSample * 8), mReserved: 0)
        let size = UInt32(MemoryLayout.size(ofValue: format))
        guard ExtAudioFileSetProperty(file, kExtAudioFileProperty_ClientDataFormat, size, &format) == noErr else {
            throw FLACError.audioMismatch
        }

        var md5 = Insecure.MD5()
        var samples = 0
        let chunk = 32_768
        var buffer = [UInt8](repeating: 0, count: chunk * frameBytes)
        while samples < limit {
            var frames = UInt32(min(chunk, limit - samples))
            let status = buffer.withUnsafeMutableBytes { bytes in
                var list = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(
                        mNumberChannels: UInt32(info.channels), mDataByteSize: UInt32(bytes.count),
                        mData: bytes.baseAddress))
                return ExtAudioFileRead(file, &frames, &list)
            }
            guard status == noErr else { throw FLACError.audioMismatch }
            if frames == 0 { break }
            md5.update(data: buffer[..<(Int(frames) * frameBytes)])
            samples += Int(frames)
        }
        return (Data(md5.finalize()), samples)
    }

    /// Where decoding runs. `AVAssetReaderOutput.Provider.next()` is async but blocks its thread until the decoder
    /// delivers; on Swift's cooperative pool (one thread per core), a few decodes at once starved it and everything
    /// stopped (seen with the tests running in parallel). Dispatch adds threads when its threads block.
    private static let decoding = DispatchQueue(label: "SalemLibrary.decoding", qos: .utility, attributes: .concurrent)

    private static func decodeOnCurrentExecutor(_ url: URL, _ info: FLACMetadata.StreamInfo) async throws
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
        while let buffer = try await samples.next() {
            let data = try buffer.withUnsafeSampleBuffer { try $0.dataBuffer?.dataBytes() } ?? Data()
            md5.update(data: data)
            bytes += data.count
        }
        // A reader that failed ends like one that finished: tell them apart.
        if reader.status == .failed { throw reader.error ?? FLACError.audioMismatch }
        reader.cancelReading()
        return (Data(md5.finalize()), bytes / frameBytes)
    }
}
