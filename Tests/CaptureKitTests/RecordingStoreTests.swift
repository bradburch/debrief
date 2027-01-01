import XCTest
import AVFoundation
@testable import CaptureKit

final class RecordingStoreTests: XCTestCase {
    var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func testManifestRoundTripAndRecoveryScan() throws {
        let dir = try RecordingStore.createSessionDirectory(root: root)
        try RecordingStore.writeManifest(.init(startedAt: Date(), finalized: false), in: dir)
        XCTAssertEqual(RecordingStore.unfinalizedSessions(root: root), [dir])
        try RecordingStore.writeManifest(.init(startedAt: Date(), finalized: true), in: dir)
        XCTAssertTrue(RecordingStore.unfinalizedSessions(root: root).isEmpty)
    }

    func testChunkURLsAreSortedByIndex() throws {
        let dir = try RecordingStore.createSessionDirectory(root: root)
        for name in ["mic-0002.wav", "mic-0000.wav", "mic-0001.wav", "sys-0000.wav"] {
            FileManager.default.createFile(atPath: dir.appendingPathComponent(name).path, contents: Data())
        }
        let mics = RecordingStore.chunkURLs(in: dir, prefix: "mic")
        XCTAssertEqual(mics.map(\.lastPathComponent), ["mic-0000.wav", "mic-0001.wav", "mic-0002.wav"])
    }

    // MARK: - Chunk start times

    /// Closed chunks of the given lengths, numbered from zero.
    private func writeChunks(seconds: [Double], in dir: URL) throws {
        for (i, seconds) in seconds.enumerated() {
            let url = dir.appendingPathComponent(String(format: "mic-%04d.wav", i))
            let file = try AVAudioFile(forWriting: url, settings: CaptureAudio.wavSettings,
                                       commonFormat: .pcmFormatInt16, interleaved: true)
            let frames = AVAudioFrameCount(seconds * 16_000)
            guard frames > 0 else { continue }
            let buf = AVAudioPCMBuffer(pcmFormat: CaptureAudio.format, frameCapacity: frames)!
            buf.frameLength = frames
            try file.write(from: buf)
        }
    }

    private func startTimes(in dir: URL) -> [TimeInterval] {
        RecordingStore.chunkStartTimes(RecordingStore.chunkURLs(in: dir, prefix: "mic"), nominalDuration: 3)
    }

    private func assertEqual(_ got: [TimeInterval], _ want: [TimeInterval], line: UInt = #line) {
        XCTAssertEqual(got.count, want.count, line: line)
        for (g, w) in zip(got, want) { XCTAssertEqual(g, w, accuracy: 0.0001, "\(got)", line: line) }
    }

    func testChunkStartTimesAddUpRealLengths() throws {
        let dir = try RecordingStore.createSessionDirectory(root: root)
        try writeChunks(seconds: [3.25, 3.1, 3, 0.5], in: dir)
        assertEqual(startTimes(in: dir), [0, 3.25, 6.35, 9.35])
        XCTAssertEqual(RecordingStore.chunkStartTimes([], nominalDuration: 3), [])
    }

    /// A chunk whose length can't be known still took up time, and everything after it would
    /// move early if it counted for nothing.
    func testChunksOfUnknowableLengthCountAsNominal() throws {
        let missing = try RecordingStore.createSessionDirectory(root: root)
        try writeChunks(seconds: [3.25, 3.25, 3.25, 3.25, 1], in: missing)
        for name in ["mic-0001.wav", "mic-0002.wav"] {
            try FileManager.default.removeItem(at: missing.appendingPathComponent(name))
        }
        assertEqual(startTimes(in: missing), [0, 9.25, 12.5])

        let first = try RecordingStore.createSessionDirectory(root: root)
        try writeChunks(seconds: [3.25, 3.25], in: first)
        try FileManager.default.removeItem(at: first.appendingPathComponent("mic-0000.wav"))
        assertEqual(startTimes(in: first), [3])

        let damaged = try RecordingStore.createSessionDirectory(root: root)
        try writeChunks(seconds: [3.25, 0, 3.25, 1], in: damaged)                         // no frames
        try Data("not audio".utf8).write(to: damaged.appendingPathComponent("mic-0002.wav"))
        assertEqual(startTimes(in: damaged), [0, 3.25, 6.25, 9.25])
    }

    /// What may be deleted along with a session: its own finished recording and nothing else.
    func testFinalizedDirectoriesMatchesOnlyThisSessionsFinishedRecording() throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        func seed(_ m: RecordingManifest) throws -> URL {
            let dir = try RecordingStore.createSessionDirectory(root: root)
            try RecordingStore.writeManifest(m, in: dir)
            return dir
        }
        let match = try seed(.init(startedAt: start, finalized: true, sessionId: 7))
        _ = try seed(.init(startedAt: start, finalized: true, sessionId: 8))    // another session
        _ = try seed(.init(startedAt: start, finalized: false, sessionId: 7))   // crash recovery's
        _ = try seed(.init(startedAt: start, finalized: true))                  // never stamped
        _ = try seed(.init(startedAt: start.addingTimeInterval(-86_400), finalized: true, sessionId: 7)) // older database
        _ = try RecordingStore.createSessionDirectory(root: root)               // no manifest

        XCTAssertEqual(RecordingStore.finalizedDirectories(sessionId: 7, startedAt: start, root: root), [match])
    }

    /// The launch sweep's whole input: marked and finished. Nothing else qualifies.
    func testOnlyMarkedFinishedDirectoriesArePendingDeletion() throws {
        func seed(finalized: Bool?, marked: Bool) throws -> URL {
            let dir = try RecordingStore.createSessionDirectory(root: root)
            if let finalized {
                try RecordingStore.writeManifest(.init(startedAt: Date(), finalized: finalized, sessionId: 7), in: dir)
            }
            if marked { try RecordingStore.markForDeletion(dir) }
            return dir
        }
        let pending = try seed(finalized: true, marked: true)
        _ = try seed(finalized: true, marked: false)
        _ = try seed(finalized: false, marked: true)   // crash recovery's
        _ = try seed(finalized: nil, marked: true)     // no manifest
        XCTAssertEqual(RecordingStore.directoriesPendingDeletion(root: root), [pending])

        try RecordingStore.deleteMarkedSession(at: pending)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pending.path))
    }

    /// A removal that fails partway must leave the directory findable for the next launch.
    func testFailedRemovalStaysPendingDeletion() throws {
        let fm = FileManager.default
        let dir = try RecordingStore.createSessionDirectory(root: root)
        try RecordingStore.writeManifest(.init(startedAt: Date(), finalized: true, sessionId: 7), in: dir)
        let chunk = dir.appendingPathComponent("mic-0000.wav")
        try Data([1]).write(to: chunk)
        try fm.setAttributes([.immutable: true], ofItemAtPath: chunk.path)
        defer { try? fm.setAttributes([.immutable: false], ofItemAtPath: chunk.path) }
        try RecordingStore.markForDeletion(dir)

        XCTAssertThrowsError(try RecordingStore.deleteMarkedSession(at: dir))
        XCTAssertEqual(RecordingStore.directoriesPendingDeletion(root: root), [dir])
    }

    func testSessionDirectoryIsPrivate() throws {
        let dir = try RecordingStore.createSessionDirectory(root: root)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: dir.path)[.posixPermissions] as? Int, 0o700)
    }

    func testDeleteSessionRemovesDirectory() throws {
        let dir = try RecordingStore.createSessionDirectory(root: root)
        try RecordingStore.deleteSession(at: dir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
    }
}
