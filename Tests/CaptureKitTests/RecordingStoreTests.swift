import XCTest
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
