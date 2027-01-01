import AVFoundation
import Foundation

public struct RecordingManifest: Codable, Equatable, Sendable {
    public var startedAt: Date
    public var finalized: Bool
    /// Stamped as soon as the session row lands, before the finalize that inserted it has
    /// finished. It closes the duplicate-session window: a crash between the insert and
    /// `finalized: true` leaves a dir that still looks recoverable, and recovering it would
    /// transcribe and insert the same interview a second time. Nil for a dir written before
    /// this field existed, and for one whose row was never inserted.
    public var sessionId: Int64?
    public init(startedAt: Date, finalized: Bool, sessionId: Int64? = nil) {
        self.startedAt = startedAt; self.finalized = finalized; self.sessionId = sessionId
    }
}

public enum RecordingStore {
    public static func appSupportRoot() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Debrief")
    }

    public static func recordingsRoot() -> URL {
        appSupportRoot().appendingPathComponent("recordings")
    }

    public static func createSessionDirectory(root: URL = recordingsRoot()) throws -> URL {
        let dir = root.appendingPathComponent(UUID().uuidString, isDirectory: false)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return dir
    }

    public static func writeManifest(_ m: RecordingManifest, in dir: URL) throws {
        let data = try JSONEncoder().encode(m)
        try data.write(to: dir.appendingPathComponent("manifest.json"), options: .atomic)
    }

    public static func readManifest(in dir: URL) -> RecordingManifest? {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("manifest.json")) else { return nil }
        return try? JSONDecoder().decode(RecordingManifest.self, from: data)
    }

    public static func chunkURLs(in dir: URL, prefix: String) -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        return files
            .filter { $0.lastPathComponent.hasPrefix("\(prefix)-") && $0.pathExtension == "wav" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// When each of one stream's chunks begins, in seconds from the start of that stream: the
    /// real lengths of the chunks before it, added up.
    ///
    /// Never `index * nominalDuration`. A chunk rolls on the first buffer that *reaches* the
    /// nominal length, so how far it overshoots depends on the stream's buffer size: a mic
    /// running at 16 kHz closes every chunk at 30.208s, and in a 100-minute call that stamped
    /// "You" 42s early — enough to put an answer before its question.
    ///
    /// `nominalDuration` stands in for a chunk whose length is unknowable: one missing from
    /// the numbering, or one that reads as empty or not at all. Only a full chunk is ever
    /// followed by another, so nominal is the right guess for it. (The last chunk before a
    /// crash reads as empty too, until `repairHeader` has been over it.)
    public static func chunkStartTimes(_ chunks: [URL], nominalDuration: TimeInterval) -> [TimeInterval] {
        var start: TimeInterval = 0
        var nextIndex = 0
        return chunks.map { url in
            let index = chunkIndex(url) ?? nextIndex
            start += Double(max(0, index - nextIndex)) * nominalDuration
            defer {
                start += duration(ofChunk: url) ?? nominalDuration
                nextIndex = index + 1
            }
            return start
        }
    }

    /// The number in `mic-0042.wav`.
    private static func chunkIndex(_ url: URL) -> Int? {
        url.deletingPathExtension().lastPathComponent.split(separator: "-").last.flatMap { Int($0) }
    }

    private static func duration(ofChunk url: URL) -> TimeInterval? {
        guard let file = try? AVAudioFile(forReading: url), file.length > 0 else { return nil }
        return Double(file.length) / file.fileFormat.sampleRate
    }

    /// Finishes the header of a chunk whose writer never got to close it.
    ///
    /// `AVAudioFile` puts samples on disk as they arrive but their count only at close, so the
    /// chunk being written when the app dies claims 0 bytes of audio in front of up to 30s of
    /// it. That is corrected in the file, not in how we read it: WhisperKit opens the file
    /// itself, and a 0-frame one comes back as a *successful*, empty transcript.
    ///
    /// Call it only on a directory claimed for a finalize, because a chunk still being recorded
    /// looks exactly the same. It overwrites the two size fields and never the audio, and a
    /// chunk whose header agrees with its file is not even opened for writing. The data size
    /// goes last, so an interrupted repair still reads as unfinished and is done again.
    ///
    /// Throws if the file can't be read, or needs repairing and can't be. Anything not laid
    /// out like the WAVs `WavChunkWriter` produces is left alone for the transcriber to judge.
    public static func repairHeader(ofChunk url: URL) throws {
        let reader = try FileHandle(forReadingFrom: url)
        defer { try? reader.close() }
        let head = [UInt8](try reader.read(upToCount: 8_192) ?? Data())   // audio starts at 4096
        let fileSize = Int(try reader.seekToEnd())

        func tag(_ at: Int) -> String { String(decoding: head[at..<at + 4], as: UTF8.self) }
        func size(_ at: Int) -> Int { (0..<4).reduce(0) { $0 | Int(head[at + $1]) << (8 * $1) } }
        guard head.count >= 12, tag(0) == "RIFF", tag(8) == "WAVE" else { return }
        var at = 12
        while at + 8 <= head.count, tag(at) != "data" { at += 8 + size(at + 4) + size(at + 4) % 2 }
        guard at + 8 <= head.count else { return }

        let audioStart = at + 8
        let claimed = size(at + 4)
        let onDisk = fileSize - audioStart
        let wholeFrames = onDisk - onDisk % Int(CaptureAudio.format.streamDescription.pointee.mBytesPerFrame)
        guard claimed == 0 || claimed > onDisk, claimed != wholeFrames else { return }

        let writer = try FileHandle(forWritingTo: url)
        defer { try? writer.close() }
        for (value, offset) in [(audioStart - 8 + wholeFrames, 4), (wholeFrames, at + 4)] {
            try writer.seek(toOffset: UInt64(offset))
            try writer.write(contentsOf: withUnsafeBytes(of: UInt32(clamping: value).littleEndian) { Data($0) })
        }
    }

    public static func unfinalizedSessions(root: URL = recordingsRoot()) -> [URL] {
        // Build child URLs by appending names to the caller-supplied `root` rather than
        // using the resolved URLs from contentsOfDirectory(at:), which canonicalizes
        // symlinked paths (e.g. /var -> /private/var on macOS) and would no longer be
        // `==` to a session URL the caller derived from the same `root`.
        // isDirectory: false pins the hint explicitly so this matches the URL shape
        // createSessionDirectory produces (no trailing slash), instead of letting
        // appendingPathComponent auto-detect the (already-existing) directory and
        // append one, which would break `==` comparisons against session URLs
        // callers already hold.
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return names.compactMap { name -> URL? in
            let dir = root.appendingPathComponent(name, isDirectory: false)
            guard let m = readManifest(in: dir) else { return nil }
            return m.finalized ? nil : dir
        }
    }

    /// Directories holding the audio of one *finished* session, for deleting along with it.
    ///
    /// An unfinalized directory never matches, whatever its stamp says: it belongs to crash
    /// recovery. `startedAt` has to agree as well as the id, because ids restart if the
    /// database is ever recreated while old recordings stay on disk.
    public static func finalizedDirectories(sessionId: Int64, startedAt: Date,
                                            root: URL = recordingsRoot()) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return names.map { root.appendingPathComponent($0, isDirectory: false) }.filter { dir in
            guard let m = readManifest(in: dir), m.finalized, m.sessionId == sessionId else { return false }
            return abs(m.startedAt.timeIntervalSince(startedAt)) < 1
        }
    }

    public static func deleteSession(at dir: URL) throws {
        try FileManager.default.removeItem(at: dir)
    }

    // MARK: - Deletion that survives a quit

    private static let deletionMarker = "delete-pending"

    /// Records, inside the directory, that the user deleted its session. Written before the
    /// removal is attempted, so one that fails or is cut short by a quit is finished at the
    /// next launch. An explicit marker because a missing session row proves nothing: a new or
    /// relocated database is missing every row.
    public static func markForDeletion(_ dir: URL) throws {
        try Data().write(to: dir.appendingPathComponent(deletionMarker))
    }

    /// Finished directories the user deleted whose removal never completed. An unfinalized or
    /// unreadable manifest never matches, marked or not.
    public static func directoriesPendingDeletion(root: URL = recordingsRoot()) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return names.map { root.appendingPathComponent($0, isDirectory: false) }.filter { dir in
            FileManager.default.fileExists(atPath: dir.appendingPathComponent(deletionMarker).path)
                && readManifest(in: dir)?.finalized == true
        }
    }

    /// Removes a marked directory, audio first. The manifest and marker go last, so a removal
    /// that stops partway is still found by `directoriesPendingDeletion`.
    public static func deleteMarkedSession(at dir: URL) throws {
        for name in try FileManager.default.contentsOfDirectory(atPath: dir.path)
        where name != deletionMarker && name != "manifest.json" {
            try FileManager.default.removeItem(at: dir.appendingPathComponent(name))
        }
        try deleteSession(at: dir)
    }
}
