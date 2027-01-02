import Foundation
import AVFoundation

public enum WavChunkWriterError: Error {
    /// Defensive backstop: the resampled-sample accumulator could not be
    /// flushed into an output buffer. Should be unreachable in practice since
    /// the accumulator grows to fit whatever the converter produces, but a
    /// thrown error here is strictly preferable to ever silently dropping
    /// audio.
    case converterOverflow
}

public enum CaptureAudio {
    /// Canonical on-disk format: 16 kHz mono Int16 — Whisper's native input rate.
    public static let format = AVAudioFormat(
        commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!

    public static let wavSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVSampleRateKey: 16_000,
        AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 16,
        AVLinearPCMIsFloatKey: false,
        AVLinearPCMIsBigEndianKey: false,
    ]

    static func silence(frames: AVAudioFrameCount, format: AVAudioFormat) -> AVAudioPCMBuffer? {
        guard let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
        silence.frameLength = frames
        // AVAudioPCMBuffer does not promise zeroed memory.
        for buffer in UnsafeMutableAudioBufferListPointer(silence.mutableAudioBufferList) {
            if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
        }
        return silence
    }

    /// The average of every channel, at the same sample rate. Nil for a non-float buffer.
    static func averagedToMono(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let source = buffer.floatChannelData,
              let format = AVAudioFormat(standardFormatWithSampleRate: buffer.format.sampleRate, channels: 1),
              let mono = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: buffer.frameLength),
              let out = mono.floatChannelData?[0] else { return nil }
        mono.frameLength = buffer.frameLength
        let channels = Int(buffer.format.channelCount)
        for i in 0..<Int(buffer.frameLength) {
            var sum: Float = 0
            for c in 0..<channels { sum += source[c][i * buffer.stride] }
            out[i] = sum / Float(channels)
        }
        return mono
    }
}

/// Writes incoming PCM buffers (any format) to sequential 16k mono WAV chunk files.
/// Not thread-safe; call from one queue/actor.
public final class WavChunkWriter {
    public private(set) var completedChunks: [URL] = []

    private let directory: URL
    private let prefix: String
    private let chunkFrames: AVAudioFramePosition
    private var currentFile: AVAudioFile?
    private var currentIndex = 0
    private var framesInCurrentChunk: AVAudioFramePosition = 0
    /// One resampler for the whole stream, never restarted between buffers. Capture arrives in
    /// small buffers that don't divide into 16 kHz (the tap's 512 frames are 170.67), so a
    /// converter flushed and reset per buffer rounds every one of them up: the system track
    /// ran 0.195% long, 12s in a 100-minute call, and "Them" drifted late against "You".
    /// The cost of keeping it is that it holds back the end of each buffer until the next one
    /// arrives; `drainConverter` collects that at `finish()` and when the input format changes.
    private var converter: AVAudioConverter?
    private var inputFormat: AVAudioFormat?

    public init(directory: URL, prefix: String, chunkDuration: TimeInterval = 30) throws {
        self.directory = directory
        self.prefix = prefix
        self.chunkFrames = AVAudioFramePosition(chunkDuration * 16_000)
    }

    public func append(_ input: AVAudioPCMBuffer) throws {
        // Past stereo the converter can't be trusted to mix: given channels with no speaker
        // layout (any multi-input audio interface) it writes pure silence, `downmix` or not.
        let buffer = input.format.channelCount > 2 ? CaptureAudio.averagedToMono(input) ?? input : input
        if buffer.format != inputFormat { try switchInput(to: buffer.format) }
        if let converter {
            try write(convert(buffer, with: converter))
        } else {
            try write(buffer)  // already in the on-disk format
        }
    }

    public func finish() throws {
        // Deferred so the chunk is closed, and its header written, even if the tail can't be.
        defer { rollChunk() }
        try drainConverter()
    }

    private func write(_ pcm: AVAudioPCMBuffer) throws {
        // A drain with nothing left, or a tiny buffer held back whole, must not open an empty chunk.
        guard pcm.frameLength > 0 else { return }
        if currentFile == nil { try openNextChunk() }
        try currentFile!.write(from: pcm)
        framesInCurrentChunk += AVAudioFramePosition(pcm.frameLength)
        if framesInCurrentChunk >= chunkFrames { rollChunk() }
    }

    private func openNextChunk() throws {
        let url = directory.appendingPathComponent(String(format: "%@-%04d.wav", prefix, currentIndex))
        currentFile = try AVAudioFile(forWriting: url, settings: CaptureAudio.wavSettings,
                                      commonFormat: .pcmFormatInt16, interleaved: true)
        framesInCurrentChunk = 0
    }

    private func rollChunk() {
        guard let file = currentFile else { return }
        let url = file.url
        currentFile = nil  // AVAudioFile flushes/closes on dealloc
        completedChunks.append(url)
        currentIndex += 1
    }

    private func switchInput(to format: AVAudioFormat) throws {
        try drainConverter()
        if format != CaptureAudio.format {
            guard let fresh = AVAudioConverter(from: format, to: CaptureAudio.format) else {
                throw NSError(domain: "WavChunkWriter", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "No converter for \(format)"])
            }
            // Off by default, and then stereo to mono keeps the left channel and discards the
            // right: a call panned right was written as silence. On, it averages the two.
            fresh.downmix = true
            converter = fresh
        }
        inputFormat = format
    }

    /// Writes the frames the resampler is still holding and retires it: a converter told its
    /// input has ended is finished for good, so a later `append` must start a new one.
    private func drainConverter() throws {
        let finished = converter
        converter = nil
        inputFormat = nil
        if let finished { try write(convert(nil, with: finished)) }
    }

    /// Resamples `buffer` to 16 kHz mono. Nil means the input has ended: returns what the
    /// converter was holding, after which that converter can't be used again.
    private func convert(_ buffer: AVAudioPCMBuffer?, with converter: AVAudioConverter) throws -> AVAudioPCMBuffer {
        // Sized as a hint only — `samples` grows to fit whatever the
        // converter actually produces, so an undersized estimate here can
        // never cause audio loss (unlike a fixed-capacity output buffer
        // would).
        var samples: [Int16] = []
        if let buffer {
            samples.reserveCapacity(Int(Double(buffer.frameLength) * 16_000 / buffer.format.sampleRate) + 64)
        }
        // AVAudioConverter's block-based convert(to:error:withInputFrom:) does not
        // drain arbitrarily large input/output in a single call — in practice it
        // only pulls/produces an internal chunk's worth (observed: 4096 frames)
        // per invocation. Handing the converter the *entire* source buffer once
        // silently drops whatever it didn't consume on that first
        // pull, since the input block contract requires fresh data each call —
        // it won't re-offer a partially-consumed buffer. So we hand-roll our own
        // frame offset into `buffer` and slice off a fresh piece each time the
        // input block is invoked, and loop the outer convert() call for as long as
        // it fills its output buffer.
        var offset: AVAudioFrameCount = 0
        var status = AVAudioConverterOutputStatus.haveData
        while status == .haveData {
            let chunk = AVAudioPCMBuffer(pcmFormat: CaptureAudio.format, frameCapacity: 4096)!
            var error: NSError?
            status = converter.convert(to: chunk, error: &error) { _, inputStatus in
                guard let buffer else {
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                guard let piece = self.makeChunk(from: buffer, offset: offset, maxFrames: 4096) else {
                    // Not `.endOfStream`: more audio is coming, so the converter keeps the
                    // frames it needs to carry on across the join.
                    inputStatus.pointee = .noDataNow
                    return nil
                }
                offset += piece.frameLength
                inputStatus.pointee = .haveData
                return piece
            }
            if let error {
                // Its state is unknown now; the next buffer starts a fresh one.
                self.converter = nil
                inputFormat = nil
                throw error
            }
            if chunk.frameLength > 0, let src = chunk.int16ChannelData?[0] {
                samples.append(contentsOf: UnsafeBufferPointer(start: src, count: Int(chunk.frameLength)))
            }
        }
        guard let out = AVAudioPCMBuffer(pcmFormat: CaptureAudio.format, frameCapacity: AVAudioFrameCount(samples.count)) else {
            throw WavChunkWriterError.converterOverflow
        }
        out.frameLength = AVAudioFrameCount(samples.count)
        if !samples.isEmpty {
            guard let dst = out.int16ChannelData?[0] else { throw WavChunkWriterError.converterOverflow }
            samples.withUnsafeBufferPointer { src in
                dst.update(from: src.baseAddress!, count: samples.count)
            }
        }
        return out
    }

    /// Copies up to `maxFrames` frames starting at `offset` out of `buffer` into a
    /// freshly allocated buffer of the same format. Works for interleaved and
    /// non-interleaved layouts alike since `mBytesPerFrame` already reflects the
    /// per-AudioBuffer stride for either layout.
    private func makeChunk(from buffer: AVAudioPCMBuffer, offset: AVAudioFrameCount, maxFrames: AVAudioFrameCount) -> AVAudioPCMBuffer? {
        guard offset < buffer.frameLength else { return nil }
        let n = min(buffer.frameLength - offset, maxFrames)
        guard let chunk = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: n) else { return nil }
        chunk.frameLength = n
        let bytesPerFrame = Int(buffer.format.streamDescription.pointee.mBytesPerFrame)
        let srcBuffers = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        let dstBuffers = UnsafeMutableAudioBufferListPointer(chunk.mutableAudioBufferList)
        for i in 0..<srcBuffers.count {
            guard let srcData = srcBuffers[i].mData, let dstData = dstBuffers[i].mData else { continue }
            memcpy(dstData, srcData.advanced(by: Int(offset) * bytesPerFrame), Int(n) * bytesPerFrame)
        }
        return chunk
    }
}
