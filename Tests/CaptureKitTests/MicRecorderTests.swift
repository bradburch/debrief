import XCTest
import AVFoundation
@testable import CaptureKit

/// What `MicRecorder` does when the input device changes under it, driven through a fake
/// input and a fake clock. That macOS posts the notification, and that a fresh AVAudioEngine
/// lands on the new device, is checklist #22.
final class MicRecorderTests: XCTestCase {
    private final class FakeInput: MicInput {
        let opens: Bool
        var onBuffer: ((AVAudioPCMBuffer) -> Void)?
        var onDeviceChange: (() -> Void)?
        var closed = false
        init(opens: Bool) { self.opens = opens }

        func open(onBuffer: @escaping (AVAudioPCMBuffer) -> Void,
                  onDeviceChange: @escaping () -> Void) throws {
            guard opens else { throw NSError(domain: "FakeInput", code: 1) }
            self.onBuffer = onBuffer
            self.onDeviceChange = onDeviceChange
        }
        func close() { closed = true }
    }

    /// One recorder writing to a scratch directory. `script` says whether each successive
    /// attempt to open a device works; past its end they all do.
    private final class Rig {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let writer: WavChunkWriter
        private(set) var recorder: MicRecorder!
        var clock: CFAbsoluteTime = 1_000
        var levels: [Float] = []
        private let lock = NSLock()
        private var made: [FakeInput] = []
        var inputs: [FakeInput] { lock.withLock { made } }

        init(script: [Bool] = [], retryDelay: TimeInterval = 0.02) throws {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            writer = try WavChunkWriter(directory: dir, prefix: "mic", chunkDuration: 2)
            recorder = MicRecorder(writer: writer, retryDelay: retryDelay, now: { [unowned self] in clock }) {
                [unowned self] in
                lock.withLock {
                    made.append(FakeInput(opens: made.count < script.count ? script[made.count] : true))
                    return made.last!
                }
            }
            recorder.onLevel = { [unowned self] in levels.append($0) }
        }
        deinit { try? FileManager.default.removeItem(at: dir) }

        /// `seconds` of audio through the newest input, in 0.1s buffers, as the clock advances.
        func speak(_ seconds: Double, rate: Double) {
            let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
            for _ in 0..<Int((seconds * 10).rounded()) {
                let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(rate / 10))!
                buffer.frameLength = buffer.frameCapacity
                for i in 0..<Int(buffer.frameLength) { buffer.floatChannelData![0][i] = 0.5 }
                clock += 0.1
                inputs.last!.onBuffer!(buffer)
            }
        }

        func waitForInputs(_ count: Int, line: UInt = #line) {
            let deadline = Date() + 5
            while inputs.count < count || (inputs.last!.opens && inputs.last!.onBuffer == nil), Date() < deadline { usleep(2_000) }
            XCTAssertEqual(inputs.count, count, line: line)
        }

        /// The finished track as one loud/quiet flag per 0.1s.
        func track() throws -> [Bool] {
            var all: [Int16] = []
            for url in writer.completedChunks {
                let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: true)
                let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4_096)!
                while file.framePosition < file.length {
                    try file.read(into: buf)
                    all.append(contentsOf: UnsafeBufferPointer(start: buf.int16ChannelData![0],
                                                               count: Int(buf.frameLength)))
                }
            }
            return stride(from: 800, to: all.count, by: 1_600).map { abs(Int(all[$0])) > 8_000 }
        }
    }

    private func flags(_ spans: [(Bool, Int)]) -> [Bool] {
        spans.flatMap { Array(repeating: $0.0, count: $0.1) }
    }

    /// The call outlives the device: audio from the new one lands at its real time, after
    /// silence as long as the outage, in the same run of chunks.
    func testRecordingContinuesOnTheNewDeviceAtTheRightTime() async throws {
        let rig = try Rig()
        try rig.recorder.startCapture()
        rig.speak(1, rate: 48_000)
        rig.clock += 2.5
        rig.inputs[0].onDeviceChange?()
        rig.waitForInputs(2)
        XCTAssertTrue(rig.inputs[0].closed)
        rig.speak(1.5, rate: 24_000)   // AirPods: a different rate
        try await rig.recorder.stop()

        XCTAssertEqual(try rig.track(), flags([(true, 10), (false, 25), (true, 15)]))
        XCTAssertEqual(rig.writer.completedChunks.map(\.lastPathComponent),
                       ["mic-0000.wav", "mic-0001.wav", "mic-0002.wav"])
    }

    /// A device that announces a change on every open (a Bluetooth profile flipping) must not
    /// rebuild the engine in a tight loop: each reopen waits out `retryDelay`.
    func testADeviceThatChangesOnEveryOpenIsReopenedAtMostOncePerDelay() async throws {
        let rig = try Rig(retryDelay: 0.1)
        try rig.recorder.startCapture()
        let deadline = Date() + 0.55
        var announced = 0
        while Date() < deadline {
            let inputs = rig.inputs
            if inputs.count > announced, let change = inputs.last?.onDeviceChange {
                announced = inputs.count
                change()
            }
            usleep(1_000)
        }
        try await rig.recorder.stop()
        XCTAssertGreaterThan(rig.inputs.count, 2, "it must keep reopening")
        XCTAssertLessThanOrEqual(rig.inputs.count, 8, "one reopen per 0.1s over 0.55s, not thousands")
    }

    /// No device yet is not the end of the recording. The meter reads silent, which is what
    /// brings up the stream warning, and the outage counts in full once a device appears.
    func testAFailedRestartIsReportedAndRetriedUntilADeviceAppears() async throws {
        let rig = try Rig(script: [true, false, false])
        try rig.recorder.startCapture()
        rig.speak(1, rate: 48_000)
        rig.levels = []
        rig.inputs[0].onDeviceChange?()
        rig.waitForInputs(4)
        // Zeroed on the change and again on every failed attempt: one zero can be dropped by
        // the coordinator's display throttle, which would leave the meter showing live audio.
        XCTAssertGreaterThanOrEqual(rig.levels.count, 3)
        XCTAssertTrue(rig.levels.allSatisfy { $0 == 0 })
        rig.clock += 4
        rig.speak(1, rate: 48_000)
        try await rig.recorder.stop()

        XCTAssertEqual(try rig.track(), flags([(true, 10), (false, 40), (true, 10)]))
    }

    /// One change can be announced more than once, and by an input already replaced.
    func testRepeatedNotificationsReopenOnce() async throws {
        let rig = try Rig()
        try rig.recorder.startCapture()
        for _ in 0..<5 { rig.inputs[0].onDeviceChange?() }
        rig.waitForInputs(2)
        try await rig.recorder.stop()   // serialized behind all five
        XCTAssertEqual(rig.inputs.count, 2)
        XCTAssertTrue(rig.inputs[1].closed)
    }

    /// Nothing may reopen the microphone once the recording has stopped: neither a late
    /// notification nor a retry that was already scheduled.
    func testNothingReopensTheDeviceAfterStop() async throws {
        let late = try Rig()
        try late.recorder.startCapture()
        try await late.recorder.stop()
        late.inputs[0].onDeviceChange?()

        let retrying = try Rig(script: [true, false], retryDelay: 0.1)
        try retrying.recorder.startCapture()
        retrying.inputs[0].onDeviceChange?()
        retrying.waitForInputs(2)
        try await retrying.recorder.stop()

        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(late.inputs.count, 1)
        XCTAssertEqual(retrying.inputs.count, 2)
    }

    func testAFailedStartThrows() throws {
        let rig = try Rig(script: [false])
        XCTAssertThrowsError(try rig.recorder.startCapture())
    }
}
