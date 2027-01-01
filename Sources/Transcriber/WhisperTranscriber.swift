import Foundation
import WhisperKit
import os

private let logger = Logger(subsystem: "com.debrief.app", category: "transcriber")

/// Raw values are variant names in the `argmaxinc/whisperkit-coreml` repo, minus the
/// `openai_whisper-` folder prefix. Each must be the *whole* rest of the folder name:
/// `localFolder` appends it and `WhisperKit.download` globs `*<variant>/*`.
///
/// Keep any addition under 1 GB: newer macOS versions are reported to run larger Core ML
/// models on the CPU on M1–M3.
public enum WhisperModel: String, Sendable, CaseIterable {
    case accurate = "small.en" // the default; an existing install already has it on disk
    case large = "large-v3-v20240930_626MB" // large-v3-turbo, compressed

    /// Where WhisperKit's own downloader puts this model (~/Documents/huggingface/…).
    var localFolder: URL {
        HubApiWrapper().localRepoLocation(.init(id: "argmaxinc/whisperkit-coreml"))
            .appendingPathComponent("openai_whisper-\(rawValue)", isDirectory: true)
    }

    /// Whether every file Core ML needs is there. Not a nicety: handed a model folder with
    /// `model.mil` missing, Core ML **segfaults** instead of throwing, so "the folder exists"
    /// would turn one interrupted download into a crash at every model load. Each file is
    /// moved into place whole once downloaded, so present means complete.
    func isComplete(at folder: URL) -> Bool {
        ["MelSpectrogram", "AudioEncoder", "TextDecoder"].allSatisfy { part in
            ["model.mil", "coremldata.bin", "metadata.json", "weights/weight.bin", "analytics/coremldata.bin"]
                .allSatisfy { file in
                    FileManager.default.fileExists(atPath: folder.appendingPathComponent("\(part).mlmodelc/\(file)").path)
                }
        }
    }
}

/// The speech model isn't usable on this Mac and couldn't be fetched. Distinct from a failed
/// decode: every chunk will fail the same way until it is fixed, and the audio is fine.
public struct SpeechModelUnavailable: LocalizedError {
    public let errorDescription: String?
}

public actor WhisperTranscriber: Transcribing {
    private let model: WhisperModel
    private var pipeTask: Task<WhisperKit, Error>?
    /// One pipeline, one transcription at a time. Being an actor is not enough: the actor
    /// releases at every `await`, so the live loop of a recording that started while an
    /// earlier session was finalizing would run `pipe.transcribe` *inside* the finalize's
    /// own call. WhisperKit holds per-transcription state on the pipeline, so that returns
    /// crossed or truncated text rather than crashing. `loadedPipe()`'s task-dedup already
    /// handles the load; this covers the decode.
    private let queue = SerialQueue()

    /// Matches Whisper special tokens like <|startoftranscript|>, <|en|>, <|0.00|>.
    private static let specialTokenRegex = try! NSRegularExpression(pattern: "<\\|[^|]*\\|>")

    public init(model: WhisperModel) { self.model = model }

    public func transcribe(wavURL: URL) async throws -> [TimedText] {
        try await queue.run { try await self.runTranscribe(wavURL: wavURL) }
    }

    /// Downloads and compiles a model that isn't on disk yet. One that is loads on first use,
    /// as always, so this doesn't hold a model in memory for a launch that never records.
    public func prepare() async throws {
        guard !model.isComplete(at: model.localFolder) else { return }
        try await queue.run { _ = try await self.loadedPipe() }
    }

    private func runTranscribe(wavURL: URL) async throws -> [TimedText] {
        let pipe = try await loadedPipe()
        let results = try await pipe.transcribe(audioPath: wavURL.path)
        return results.flatMap { result in
            result.segments.map { seg in
                TimedText(start: TimeInterval(seg.start), text: Self.stripSpecialTokens(seg.text))
            }
        }
    }

    private static func stripSpecialTokens(_ text: String) -> String {
        let range = NSRange(text.startIndex..., in: text)
        let stripped = specialTokenRegex.stringByReplacingMatches(in: text, range: range, withTemplate: "")
        return stripped.trimmingCharacters(in: .whitespaces)
    }

    private func loadedPipe() async throws -> WhisperKit {
        if let pipeTask {
            return try await pipeTask.value
        }
        let model = self.model
        let task = Task {
            try await Self.load(model)
        }
        pipeTask = task
        do {
            return try await task.value
        } catch {
            pipeTask = nil  // allow retry after a failed load (e.g. network error)
            logger.error("speech model \(model.rawValue, privacy: .public) failed to load: \(error.localizedDescription, privacy: .public)")
            throw error
        }
    }

    /// A model already on disk loads with no network call. `WhisperKitConfig(model:)` would ask
    /// Hugging Face for the file list on every launch even with the model cached, so a launch
    /// with no network could not transcribe at all.
    private static func load(_ model: WhisperModel) async throws -> WhisperKit {
        if model.isComplete(at: model.localFolder) { return try await load(from: model.localFolder) }
        let downloaded: URL
        do {
            // Fetches only the files that are missing, so this also resumes a partial download.
            downloaded = try await WhisperKit.download(variant: model.rawValue)
        } catch {
            throw SpeechModelUnavailable(errorDescription:
                "the speech model (\(model.rawValue)) isn’t fully downloaded, and downloading it failed — connect to the internet and try again (\(error.localizedDescription))")
        }
        return try await load(from: downloaded)
    }

    private static func load(from folder: URL) async throws -> WhisperKit {
        try await WhisperKit(WhisperKitConfig(modelFolder: folder.path, load: true, download: false))
    }
}
