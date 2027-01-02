import Foundation
import AVFoundation
import os

/// The device-facing half of `MicRecorder`, split out so the handling of a device change can
/// be tested without a microphone. Opened once and discarded: a new device gets a new input.
protocol MicInput: AnyObject {
    /// Delivers the current default input's buffers until `close()`. `onDeviceChange` reports
    /// that delivery has stopped because the hardware changed. Cleans up after itself on a throw.
    func open(onBuffer: @escaping (AVAudioPCMBuffer) -> Void,
              onDeviceChange: @escaping () -> Void) throws
    func close()
}

private final class EngineMicInput: MicInput {
    private let engine = AVAudioEngine()
    private var observer: NSObjectProtocol?

    func open(onBuffer: @escaping (AVAudioPCMBuffer) -> Void,
              onDeviceChange: @escaping () -> Void) throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        // No usable input device, which happens briefly while one replaces another.
        // `installTap` answers this format with an Objective-C exception, i.e. a crash.
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw NSError(domain: "MicRecorder", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "No microphone available"])
        }
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { _ in onDeviceChange() }
        // `format: nil` takes whatever the node has at install time. Passing the format read
        // above raises an uncatchable exception if the hardware changed in between, which is
        // likeliest exactly when this runs: during a device switch.
        input.installTap(onBus: 0, bufferSize: 4096, format: nil) { buffer, _ in onBuffer(buffer) }
        do {
            try engine.start()
        } catch {
            close()
            throw error
        }
    }

    func close() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }
}

/// Captures the default input device via AVAudioEngine and streams buffers
/// into a WavChunkWriter (which converts to 16k mono Int16).
///
/// When the input device changes mid-call (AirPods connect, a USB mic is unplugged) the
/// engine stops itself and only posts a notification, so the recorder reopens the new
/// default device and carries on in the same chunk sequence; see `restart` and `write`.
///
/// `writer` is optional: with `nil` the recorder still opens the device and
/// reports `onLevel`, but writes nothing. That is the level-monitor mode the
/// menu-bar popover uses to show input before you commit to a recording.
/// It must stay a nil writer rather than a scratch-directory one — anything
/// that creates a session directory under the recordings root would be picked
/// up by `RecordingStore.unfinalizedSessions()` as a phantom crash recovery.
///
/// Hardware capture is not exercised by the unit test suite — permissions and
/// a real input device aren't available in CI/sandbox environments. Manual
/// verification is covered by the Task 16 checklist.
public final class MicRecorder: StreamRecorder, @unchecked Sendable {
    public var onLevel: (@Sendable (Float) -> Void)?

    private let writer: WavChunkWriter?
    private let makeInput: () -> MicInput
    private let retryDelay: TimeInterval
    private let now: () -> CFAbsoluteTime
    private let queue = DispatchQueue(label: "debrief.mic-writer")
    private static let logger = Logger(subsystem: "com.debrief.app", category: "capture")

    /// Serializes opening, reopening and closing the device, so a device change can't
    /// interleave with `stop()` or with another change. The two below are only touched here.
    private let control = DispatchQueue(label: "debrief.mic-control")
    private var input: MicInput?
    /// Identifies the current input. Bumped by every open and by `stop()`, never reused, so a
    /// notification or retry that arrives late no longer matches and does nothing.
    private var generation = 0

    /// Where the track has got to on the wall clock, and which input wrote it. Only touched
    /// from `queue` once buffers are flowing.
    private var trackEnd: CFAbsoluteTime = 0
    private var writtenGeneration = 0

    public convenience init(writer: WavChunkWriter?) {
        self.init(writer: writer, makeInput: { EngineMicInput() })
    }

    init(writer: WavChunkWriter?, retryDelay: TimeInterval = 1,
         now: @escaping () -> CFAbsoluteTime = CFAbsoluteTimeGetCurrent,
         makeInput: @escaping () -> MicInput) {
        self.writer = writer
        self.retryDelay = retryDelay
        self.now = now
        self.makeInput = makeInput
    }

    public func start() async throws {
        let granted = await AVCaptureDevice.requestAccess(for: .audio)
        guard granted else {
            throw NSError(domain: "MicRecorder", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Microphone permission denied"])
        }
        try startCapture()
    }

    func startCapture() throws {
        try control.sync {
            generation += 1
            queue.sync {
                trackEnd = now()
                writtenGeneration = generation
            }
            try openInput()
        }
    }

    /// On `control`.
    private func openInput() throws {
        let fresh = makeInput()
        let current = generation
        try fresh.open(
            onBuffer: { [weak self] in self?.handle($0, from: current) },
            // Only hops to `control`, holding no strong reference on the way: releasing the
            // engine on the thread that posts its notification can deadlock.
            onDeviceChange: { [weak self, control] in control.async { self?.restart(after: current) } })
        input = fresh
    }

    /// On `control`. Replaces the input `stale` with one on whatever device is now the
    /// default, and keeps trying while there is none: the next device to appear has no
    /// running engine to announce it. Until then no buffers arrive, so the meter is zeroed
    /// and the coordinator's "No audio on mic stream" warning comes up.
    private func restart(after stale: Int) {
        guard generation == stale else { return }
        generation += 1
        let next = generation
        // The meter keeps its last reading until told otherwise, and the coordinator drops a
        // reading that lands within 0.1s of the one before, so zero it on every pass.
        onLevel?(0)
        if let old = input {
            // A device change. Close now, reopen after `retryDelay`: a device that posts a
            // change on every open (a Bluetooth profile flipping) would otherwise rebuild the
            // engine in a tight loop. The silence pad covers the wait.
            old.close()
            input = nil
            Self.logger.info("MicRecorder: input device changed, reopening")
        } else {
            do {
                try openInput()
                Self.logger.info("MicRecorder: capture restarted")
                return
            } catch {
                Self.logger.error("MicRecorder: reopening the microphone failed, retrying: \(String(describing: error), privacy: .public)")
            }
        }
        control.asyncAfter(deadline: .now() + retryDelay) { [weak self] in self?.restart(after: next) }
    }

    private func handle(_ buffer: AVAudioPCMBuffer, from source: Int) {
        onLevel?(LevelMeter.rms(buffer))
        guard let writer else { return }
        let arrived = now()
        queue.async {
            do {
                try self.write(buffer, from: source, arrived: arrived, to: writer)
            } catch {
                Self.logger.error("MicRecorder: writer.append failed: \(String(describing: error), privacy: .public)")
            }
        }
    }

    /// On `queue`. The first buffer from a reopened input is preceded by silence for the time
    /// no device was delivering. Without it every later "you" segment would land early in
    /// `TranscriptMerger.merge(you:them:)`, as `SystemAudioRecorder.padSilenceToNow` explains.
    ///
    /// Unlike there, only a reopen pads. This stream never idles, so a continuous comparison
    /// with the wall clock would see nothing but the mic's own clock drift and splice silence
    /// into speech to correct it.
    private func write(_ buffer: AVAudioPCMBuffer, from source: Int, arrived: CFAbsoluteTime,
                       to writer: WavChunkWriter) throws {
        if source != writtenGeneration {
            writtenGeneration = source
            let rate = buffer.format.sampleRate
            // A buffer arrives once it is full, so its audio began that much earlier.
            var missing = Int64((arrived - trackEnd) * rate) - Int64(buffer.frameLength)
            while missing > 0 {
                let frames = AVAudioFrameCount(min(missing, Int64(rate)))  // ≤1s per piece
                guard let silence = CaptureAudio.silence(frames: frames, format: buffer.format) else { break }
                try writer.append(silence)
                missing -= Int64(frames)
            }
        }
        trackEnd = arrived
        try writer.append(buffer)
    }

    public func stop() async throws {
        control.sync {
            generation += 1
            input?.close()
            input = nil
        }
        // Best-effort drain: block until every append already enqueued before
        // this point has run, so finish() (enqueued below) doesn't race ahead
        // of in-flight appends. The tap callback fires on an audio-render
        // thread and dispatches its append async onto `queue`; a tap
        // invocation that was mid-flight at the exact instant removeTap/
        // engine.stop() ran could still enqueue its append concurrently with
        // this sync — at most one tap buffer (~0.1s at the 4096-frame/typical
        // sample-rate tap size) racing the exact stop instant can be lost.
        // End-to-end verification of stop() behavior against real hardware is
        // covered by Task 16's manual checklist.
        queue.sync {}
        guard let writer else { return }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            queue.async {
                do { try writer.finish(); cont.resume() } catch { cont.resume(throwing: error) }
            }
        }
    }
}
