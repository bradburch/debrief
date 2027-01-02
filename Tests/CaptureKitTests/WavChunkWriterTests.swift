import XCTest
import AVFoundation
@testable import CaptureKit

final class WavChunkWriterTests: XCTestCase {
    func makeBuffer(seconds: Double, value: Float = 0.25) -> AVAudioPCMBuffer {
        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let frames = AVAudioFrameCount(seconds * 16_000)
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames)!
        buf.frameLength = frames
        for i in 0..<Int(frames) { buf.floatChannelData![0][i] = value }
        return buf
    }

    func testChunksRollAtDuration() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let writer = try WavChunkWriter(directory: dir, prefix: "mic", chunkDuration: 1.0)
        try writer.append(makeBuffer(seconds: 0.6))
        XCTAssertEqual(writer.completedChunks.count, 0)
        try writer.append(makeBuffer(seconds: 0.6)) // crosses 1.0s -> rolls chunk 0
        XCTAssertEqual(writer.completedChunks.count, 1)
        try writer.append(makeBuffer(seconds: 0.3)) // opens chunk 1
        try writer.finish()                          // closes partial chunk 1
        XCTAssertEqual(writer.completedChunks.count, 2)
        XCTAssertEqual(writer.completedChunks[0].lastPathComponent, "mic-0000.wav")
        XCTAssertEqual(writer.completedChunks[1].lastPathComponent, "mic-0001.wav")
    }

    func testWrittenChunkIsReadable16kMono() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let writer = try WavChunkWriter(directory: dir, prefix: "sys", chunkDuration: 10)
        try writer.append(makeBuffer(seconds: 0.5))
        try writer.finish()
        let file = try AVAudioFile(forReading: writer.completedChunks[0])
        XCTAssertEqual(file.fileFormat.sampleRate, 16_000)
        XCTAssertEqual(file.fileFormat.channelCount, 1)
        XCTAssertEqual(Double(file.length), 0.5 * 16_000, accuracy: 16) // within 1ms
    }

    /// Production case: 48 kHz mic input resampled down to 16 kHz through a real
    /// AVAudioConverter (not the passthrough path). The output buffer in
    /// `convertTo16kMono` is sized `frameLength * ratio + 64`; a real resampler's
    /// filter latency/tail can exceed that margin, and `appendSamples` silently
    /// drops overflowing frames. This test pins that no audio is lost and that
    /// the signal (not just silence) survives the round trip.
    func testRealResample48kTo16kDropsNoAudio() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let writer = try WavChunkWriter(directory: dir, prefix: "mic48", chunkDuration: 60)

        let sourceRate = 48_000.0
        let seconds = 2.0
        let srcFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sourceRate, channels: 1, interleaved: false)!
        let frames = AVAudioFrameCount(seconds * sourceRate)
        let buf = AVAudioPCMBuffer(pcmFormat: srcFmt, frameCapacity: frames)!
        buf.frameLength = frames
        // Constant non-zero value so any surviving sample proves non-silence.
        for i in 0..<Int(frames) { buf.floatChannelData![0][i] = 0.25 }

        try writer.append(buf)
        try writer.finish()

        XCTAssertEqual(writer.completedChunks.count, 1)
        let file = try AVAudioFile(forReading: writer.completedChunks[0])
        XCTAssertEqual(file.fileFormat.sampleRate, 16_000)
        XCTAssertEqual(file.fileFormat.channelCount, 1)

        let expectedFrames = seconds * 16_000
        XCTAssertEqual(Double(file.length), expectedFrames, accuracy: 64,
                        "resampled chunk lost audio frames: got \(file.length), expected ~\(expectedFrames)")

        let intFile = try AVAudioFile(forReading: writer.completedChunks[0],
                                       commonFormat: .pcmFormatInt16, interleaved: true)
        let readBuf = AVAudioPCMBuffer(pcmFormat: intFile.processingFormat, frameCapacity: AVAudioFrameCount(intFile.length))!
        try intFile.read(into: readBuf)
        XCTAssertGreaterThan(readBuf.frameLength, 0)
        var sawNonZero = false
        if let data = readBuf.int16ChannelData?[0] {
            for i in 0..<Int(readBuf.frameLength) where data[i] != 0 {
                sawNonZero = true
                break
            }
        }
        XCTAssertTrue(sawNonZero, "resampled chunk is entirely silent — signal was lost")
    }

    // MARK: - Frame accounting across buffers
    //
    // Capture arrives in small buffers whose length rarely divides into the output rate: a
    // 512-frame tap buffer is 170.67 frames at 16 kHz. Resampled on its own, each one rounds
    // up, and the track runs long by a fraction that grows with the call — 12s in 100 minutes.

    private func makeWriter(chunkDuration: TimeInterval = 600) throws -> (WavChunkWriter, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (try WavChunkWriter(directory: dir, prefix: "sys", chunkDuration: chunkDuration), dir)
    }

    /// A 440 Hz tone, continuous across calls through `phase`. The tap's real shape by default.
    private func tone(frames: Int, rate: Double, phase: inout Double, channels: AVAudioChannelCount = 2,
                      interleaved: Bool = true) -> AVAudioPCMBuffer {
        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate,
                                channels: channels, interleaved: interleaved)!
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(frames))!
        buf.frameLength = AVAudioFrameCount(frames)
        let data = buf.floatChannelData!
        for i in 0..<frames {
            let v = Float(0.3 * sin(phase))
            phase += 2 * .pi * 440 / rate
            for c in 0..<Int(channels) {
                if interleaved { data[0][i * Int(channels) + c] = v } else { data[c][i] = v }
            }
        }
        return buf
    }

    /// Reads to the end in a loop: one `read(into:)` may return short, at a multiple of 4096
    /// frames, which hides exactly the error these tests look for.
    private func samples(_ urls: [URL]) throws -> [Int16] {
        var all: [Int16] = []
        for url in urls {
            let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: true)
            let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4_096)!
            let start = all.count
            while file.framePosition < file.length {
                try file.read(into: buf)
                all.append(contentsOf: UnsafeBufferPointer(start: buf.int16ChannelData![0],
                                                           count: Int(buf.frameLength)))
            }
            XCTAssertEqual(all.count - start, Int(file.length), "could not read all of \(url.lastPathComponent)")
        }
        return all
    }

    private func assertExactLength(rate: Double, frames: Int, buffers: Int,
                                   channels: AVAudioChannelCount = 2, interleaved: Bool = true,
                                   line: UInt = #line) throws {
        let (writer, dir) = try makeWriter()
        defer { try? FileManager.default.removeItem(at: dir) }
        var phase = 0.0
        for _ in 0..<buffers {
            try writer.append(tone(frames: frames, rate: rate, phase: &phase,
                                   channels: channels, interleaved: interleaved))
        }
        try writer.finish()
        XCTAssertEqual(Double(try samples(writer.completedChunks).count),
                       Double(frames * buffers) * 16_000 / rate, accuracy: 1,
                       "\(buffers) buffers of \(frames) at \(rate) Hz", line: line)
    }

    func testManySmallBuffersProduceExactlyTheCapturedDuration() throws {
        try assertExactLength(rate: 48_000, frames: 512, buffers: 3_000)   // the tap: 32s
        try assertExactLength(rate: 44_100, frames: 512, buffers: 3_000)
        try assertExactLength(rate: 24_000, frames: 4_096, buffers: 120,   // a Bluetooth mic
                              channels: 1, interleaved: false)
    }

    /// Nothing may be lost or repeated where one buffer meets the next, nor at the end, where
    /// the resampler is still holding the last few frames. Compared against the ideal tone
    /// sample by sample, so a file of the right length with a dropped tail still fails.
    func testResampledAudioIsContinuousThroughToTheLastFrame() throws {
        let (writer, dir) = try makeWriter(chunkDuration: 1)   // rolls mid-tone, twice
        defer { try? FileManager.default.removeItem(at: dir) }
        var phase = 0.0
        for _ in 0..<225 { try writer.append(tone(frames: 512, rate: 48_000, phase: &phase)) }   // 2.4s
        let beforeFinish = try samples(writer.completedChunks).count
        try writer.finish()

        XCTAssertEqual(writer.completedChunks.count, 3)
        XCTAssertGreaterThanOrEqual(beforeFinish, 32_000)
        let got = try samples(writer.completedChunks)
        XCTAssertEqual(got.count, 38_400, accuracy: 1)
        // The very ends are the filter's edge: the tone starts and stops dead there.
        let worst = (20..<got.count - 20).map { i in
            abs(Double(got[i]) / 32_768 - 0.3 * sin(2 * .pi * 440 * Double(i) / 16_000))
        }.max()!
        XCTAssertLessThan(worst, 0.01, "the track jumps, repeats or drifts somewhere")
        let tailRMS = (got.suffix(36).map { pow(Double($0) / 32_768, 2) }.reduce(0, +) / 36).squareRoot()
        XCTAssertGreaterThan(tailRMS, 0.1, "the end of the recording is missing")
    }

    /// Audio on any one channel must reach the mono file. The converter's default for stereo
    /// keeps the left and discards the right, so a call panned right was written as silence;
    /// for an interface with more channels and no speaker layout it discards them all.
    func testAudioOnASingleChannelSurvivesTheDownmix() throws {
        let quad = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, interleaved: false,
                                 channelLayout: AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 4)!)
        let stereo = [true, false].map {
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: $0)!
        }
        for format in stereo + [quad] {
            let channels = Int(format.channelCount)
            for live in 0..<channels {
                let (writer, dir) = try makeWriter()
                defer { try? FileManager.default.removeItem(at: dir) }
                for _ in 0..<100 {
                    let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480)!
                    buf.frameLength = 480
                    for c in 0..<channels {
                        for i in 0..<480 { buf.floatChannelData![c][i * buf.stride] = c == live ? 0.8 : 0 }
                    }
                    try writer.append(buf)
                }
                try writer.finish()
                let got = try samples(writer.completedChunks)
                XCTAssertEqual(got.count, 16_000, accuracy: 1)
                XCTAssertEqual(Double(got[8_000]) / 32_768, 0.8 / Double(channels), accuracy: 0.01,
                               "channel \(live) of \(format)")
            }
        }
    }

    /// The input rate can change under a writer. What the old converter was still holding
    /// belongs before the new audio, and no frames may go missing at the seam.
    func testARateChangeMidStreamLosesNothing() throws {
        let (writer, dir) = try makeWriter()
        defer { try? FileManager.default.removeItem(at: dir) }
        var phase = 0.0
        for _ in 0..<300 { try writer.append(tone(frames: 512, rate: 48_000, phase: &phase)) }
        for _ in 0..<300 { try writer.append(tone(frames: 512, rate: 44_100, phase: &phase)) }
        for _ in 0..<10 { try writer.append(makeBuffer(seconds: 0.1)) }
        try writer.finish()

        let expected = 300 * 512 * 16_000 / 48_000.0 + 300 * 512 * 16_000 / 44_100.0 + 16_000
        XCTAssertEqual(Double(try samples(writer.completedChunks).count), expected, accuracy: 3)
    }

    /// Stopping exactly as a chunk rolls, with nothing left in the resampler, must not leave
    /// an empty chunk behind for the transcriber to open.
    func testStoppingOnAChunkBoundaryAddsNoEmptyChunk() throws {
        let (writer, dir) = try makeWriter(chunkDuration: 1)
        defer { try? FileManager.default.removeItem(at: dir) }
        try writer.append(makeBuffer(seconds: 1))
        try writer.finish()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["sys-0000.wav"])
    }

    /// `stop()` can be reached twice, and a writer that never heard anything is finished too.
    /// A buffer that lands just after the stop (MicRecorder's known race) is kept, not fed to
    /// a resampler that has already been told the stream ended.
    func testFinishingTwiceOrEmptyAddsNothingAndALateBufferIsKept() throws {
        let (empty, emptyDir) = try makeWriter()
        defer { try? FileManager.default.removeItem(at: emptyDir) }
        try empty.finish()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: emptyDir.path), [])

        let (writer, dir) = try makeWriter()
        defer { try? FileManager.default.removeItem(at: dir) }
        var phase = 0.0
        for _ in 0..<10 { try writer.append(tone(frames: 512, rate: 48_000, phase: &phase)) }
        try writer.finish()
        let once = try samples(writer.completedChunks).count
        try writer.finish()
        XCTAssertEqual(writer.completedChunks.count, 1)
        XCTAssertEqual(try samples(writer.completedChunks).count, once)

        for _ in 0..<10 { try writer.append(tone(frames: 512, rate: 48_000, phase: &phase)) }
        try writer.finish()
        XCTAssertEqual(writer.completedChunks.count, 2)
        XCTAssertEqual(try samples(writer.completedChunks).count, once * 2)
    }
}
