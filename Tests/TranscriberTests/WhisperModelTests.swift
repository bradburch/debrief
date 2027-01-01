import XCTest
@testable import Transcriber

final class WhisperModelTests: XCTestCase {
    /// If the package ever moves its cache, every install silently re-downloads its model.
    func testLocalFolderIsWhereExistingInstallsHaveTheModel() {
        let models = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("huggingface/models/argmaxinc/whisperkit-coreml")
        XCTAssertEqual(WhisperModel.accurate.localFolder.path,
                       models.appendingPathComponent("openai_whisper-small.en").path)
        XCTAssertEqual(WhisperModel.large.localFolder.path,
                       models.appendingPathComponent("openai_whisper-large-v3-v20240930_626MB").path)
    }

    /// Core ML segfaults on a model folder with a file missing, so an interrupted download
    /// must never read as a usable model.
    func testModelWithAnyFileMissingIsIncomplete() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: folder) }
        let model = WhisperModel.accurate
        XCTAssertFalse(model.isComplete(at: folder))
        var files: [URL] = []
        for part in ["MelSpectrogram", "AudioEncoder", "TextDecoder"] {
            for file in ["model.mil", "coremldata.bin", "metadata.json", "weights/weight.bin", "analytics/coremldata.bin"] {
                let url = folder.appendingPathComponent("\(part).mlmodelc/\(file)")
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data([1]).write(to: url)
                files.append(url)
            }
        }
        XCTAssertTrue(model.isComplete(at: folder))
        for url in files {
            try fm.removeItem(at: url)
            XCTAssertFalse(model.isComplete(at: folder), url.path)
            try Data([1]).write(to: url)
        }
    }
}
