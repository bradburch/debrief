import XCTest
import Store
@testable import CoachingEngine

final class CoachingExportTests: XCTestCase {
    private func makeService(_ db: AppDatabase) -> CoachingService {
        // llm is unused by export; any client is fine.
        CoachingService(db: db, prompts: PromptStore(directory: URL(fileURLWithPath: "/tmp/none")),
                        llm: AnthropicClient(apiKey: "", model: "x"))
    }

    private func seedSession(_ db: AppDatabase, company: String) throws -> Int64 {
        let c = try db.fetchOrCreateCompany(named: company)
        let s = try db.insertSession(InterviewSession(
            id: nil, companyId: c.id!, roundType: .behavioral, date: Date(timeIntervalSince1970: 1_700_000_000),
            durationSeconds: 600, contextNotes: "", coachingStatus: .complete))
        _ = try db.insertSegments([
            TranscriptSegmentRecord(id: nil, sessionId: s.id!, speaker: .you, tStart: 0, text: "Hello there.")
        ])
        return s.id!
    }

    func testExportSessionWritesFile() throws {
        let db = try AppDatabase.inMemory()
        let id = try seedSession(db, company: "Acme")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try makeService(db).exportSession(id: id, to: dir)

        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertEqual(files.count, 1)
        let contents = try String(contentsOf: dir.appendingPathComponent(files[0]), encoding: .utf8)
        XCTAssertTrue(contents.contains("# Acme — Behavioral"))
        XCTAssertTrue(contents.contains("Hello there."))
    }

    func testExportSessionIsIdempotent() throws {
        let db = try AppDatabase.inMemory()
        let id = try seedSession(db, company: "Acme")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let service = makeService(db)

        try service.exportSession(id: id, to: dir)
        try service.exportSession(id: id, to: dir)

        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertEqual(files.count, 1)
    }

    /// Exports are found by date, id and header, so a copy from before a rename goes too —
    /// and nothing else in a folder the user chose does.
    func testDeleteExportsRemovesOnlyThisSessionsFiles() throws {
        let db = try AppDatabase.inMemory()
        let id = try seedSession(db, company: "Acme")
        let other = try seedSession(db, company: "Globex")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let service = makeService(db)
        try service.exportSession(id: id, to: dir)
        try service.exportSession(id: other, to: dir)
        _ = try db.renameSession(id: id, companyNamed: "Initech")
        try service.exportSession(id: id, to: dir)
        let mine = "2023-11-14-my-own-notes-\(id).md"
        try "my notes".write(to: dir.appendingPathComponent(mine), atomically: true, encoding: .utf8)

        try CoachingService.deleteExports(of: XCTUnwrap(db.sessionDetail(id: id)), in: dir)

        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: dir.path)),
                       [mine, SessionMarkdown.filename(for: try XCTUnwrap(db.sessionDetail(id: other)))])
    }

    /// A folder Debrief creates is private; one the user already had keeps its mode.
    func testExportFolderModeIsSetOnlyWhenCreated() throws {
        let db = try AppDatabase.inMemory()
        let id = try seedSession(db, company: "Acme")
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let existing = root.appendingPathComponent("existing"), created = root.appendingPathComponent("created")
        try fm.createDirectory(at: existing, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        for dir in [existing, created] { try makeService(db).exportSession(id: id, to: dir) }
        func mode(_ url: URL) throws -> Int? { try fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int }
        XCTAssertEqual(try mode(existing), 0o755)
        XCTAssertEqual(try mode(created), 0o700)
    }

    func testExportAllWritesOnePerSession() throws {
        let db = try AppDatabase.inMemory()
        _ = try seedSession(db, company: "Acme")
        _ = try seedSession(db, company: "Globex")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

        let errors = makeService(db).exportAll(to: dir)
        XCTAssertTrue(errors.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).count, 2)
    }
}
