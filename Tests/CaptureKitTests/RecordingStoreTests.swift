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

    // MARK: - Chunks a crash left unclosed

    /// The same audio twice: as it was on disk while still being written, which is what a crash
    /// leaves behind, and as a normal close finished it.
    private func crashedAndClosed(frames: Int, in dir: URL, name: String = "mic-0000.wav") throws
        -> (crashed: URL, closed: Data) {
        let url = dir.appendingPathComponent("open.tmp.wav")
        var file: AVAudioFile? = try AVAudioFile(forWriting: url, settings: CaptureAudio.wavSettings,
                                                 commonFormat: .pcmFormatInt16, interleaved: true)
        let buf = AVAudioPCMBuffer(pcmFormat: CaptureAudio.format, frameCapacity: AVAudioFrameCount(frames))!
        buf.frameLength = buf.frameCapacity
        for i in 0..<frames { buf.int16ChannelData![0][i] = Int16(i % 1_000 + 1) }
        try file!.write(from: buf)
        let crashed = dir.appendingPathComponent(name)
        try FileManager.default.copyItem(at: url, to: crashed)
        file = nil
        defer { try? FileManager.default.removeItem(at: url) }
        return (crashed, try Data(contentsOf: url))
    }

    private func frames(_ url: URL) throws -> Int { Int(try AVAudioFile(forReading: url).length) }

    func testRepairGivesACrashedChunkTheHeaderACloseWouldHave() throws {
        let dir = try RecordingStore.createSessionDirectory(root: root)
        let (crashed, closed) = try crashedAndClosed(frames: 7_001, in: dir)
        XCTAssertEqual(try frames(crashed), 0, "not the damage a crash does; this test proves nothing")

        try RecordingStore.repairHeader(ofChunk: crashed)

        XCTAssertEqual(try frames(crashed), 7_001)
        XCTAssertEqual(try Data(contentsOf: crashed), closed)
    }

    /// The last write can be cut anywhere, including between the two bytes of a sample.
    func testRepairRoundsDownToAWholeFrame() throws {
        let dir = try RecordingStore.createSessionDirectory(root: root)
        let (crashed, closed) = try crashedAndClosed(frames: 7_001, in: dir)
        try (try Data(contentsOf: crashed) + [0x7F]).write(to: crashed)
        try RecordingStore.repairHeader(ofChunk: crashed)
        XCTAssertEqual(try frames(crashed), 7_001)
        XCTAssertEqual(try Data(contentsOf: crashed), closed + [0x7F], "only the header may change")

        // The other disagreement: a header promising more than the file holds.
        let short = dir.appendingPathComponent("mic-0001.wav")
        try closed.dropLast(1_001).write(to: short)   // 500 frames and half of another
        try RecordingStore.repairHeader(ofChunk: short)
        XCTAssertEqual(try frames(short), 6_500)
        let size = try Data(contentsOf: short)[4_092..<4_096]
        XCTAssertEqual(size.reversed().reduce(0) { $0 << 8 | Int($1) }, 13_000)
    }

    /// Read-only as well as compared, so that even opening one of these for writing would throw.
    func testRepairNeverWritesToAFileThatDoesNotNeedIt() throws {
        let dir = try RecordingStore.createSessionDirectory(root: root)
        try writeChunks(seconds: [1.3, 0], in: dir)   // full, and closed with no audio
        for (name, bytes) in [("mic-0002.wav", "not audio"), ("mic-0003.wav", ""), ("mic-0004.wav", "RIFF1234WAVEfmt ")] {
            try Data(bytes.utf8).write(to: dir.appendingPathComponent(name))
        }
        // More in the file than audio: those extra bytes are not samples.
        try (try Data(contentsOf: dir.appendingPathComponent("mic-0000.wav")) + Data("LIST\u{4}\0\0\0abcd".utf8))
            .write(to: dir.appendingPathComponent("mic-0005.wav"))
        let urls = RecordingStore.chunkURLs(in: dir, prefix: "mic")
        XCTAssertEqual(urls.count, 6)
        for url in urls {
            try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: url.path)
            let before = try Data(contentsOf: url)
            XCTAssertNoThrow(try RecordingStore.repairHeader(ofChunk: url), url.lastPathComponent)
            XCTAssertEqual(try Data(contentsOf: url), before, url.lastPathComponent)
        }
        let (crashed, _) = try crashedAndClosed(frames: 100, in: dir, name: "sys-0000.wav")
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: crashed.path)
        XCTAssertThrowsError(try RecordingStore.repairHeader(ofChunk: crashed), "a failed repair must not pass for a good one")
    }

    func testChunkStartTimesCountARepairedChunkAtItsRealLength() throws {
        let dir = try RecordingStore.createSessionDirectory(root: root)
        let (crashed, _) = try crashedAndClosed(frames: 52_000, in: dir)   // 3.25s
        try writeChunks(seconds: [1], in: root)
        try FileManager.default.copyItem(at: root.appendingPathComponent("mic-0000.wav"),
                                         to: dir.appendingPathComponent("mic-0001.wav"))
        assertEqual(startTimes(in: dir), [0, 3])
        try RecordingStore.repairHeader(ofChunk: crashed)
        assertEqual(startTimes(in: dir), [0, 3.25])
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
