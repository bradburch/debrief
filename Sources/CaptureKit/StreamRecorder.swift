import Foundation
import AVFoundation

/// A single audio source (microphone or system audio) that can be started
/// and stopped, and that reports a running RMS level via `onLevel`.
public protocol StreamRecorder: AnyObject, Sendable {
    var onLevel: (@Sendable (Float) -> Void)? { get set }
    func start() async throws
    func stop() async throws
}

/// Pure RMS level metering — no I/O, fully unit-testable.
public enum LevelMeter {
    /// 0.0–1.0-ish RMS across every channel of `buffer`. Supports Float32
    /// (values already in -1...1) and Int16 (normalized by Int16.max)
    /// sample formats. Returns 0 for an empty buffer or an unsupported format.
    public static func rms(_ buffer: AVAudioPCMBuffer) -> Float {
        // Every channel counts: audio on the right channel alone must not meter as silence.
        // `channelData[c]` is that channel's first sample and `stride` the distance to its
        // next one, which covers interleaved and non-interleaved layouts alike.
        let frames = Int(buffer.frameLength), channels = Int(buffer.format.channelCount)
        guard frames > 0, channels > 0 else { return 0 }
        var sum: Float = 0
        if let floats = buffer.floatChannelData {
            for c in 0..<channels {
                for i in 0..<frames {
                    let v = floats[c][i * buffer.stride]
                    sum += v * v
                }
            }
        } else if let ints = buffer.int16ChannelData {
            for c in 0..<channels {
                for i in 0..<frames {
                    let v = Float(ints[c][i * buffer.stride]) / Float(Int16.max)
                    sum += v * v
                }
            }
        }
        return (sum / Float(frames * channels)).squareRoot()
    }
}
