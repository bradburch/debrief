import XCTest
@testable import CoachingEngine
import Store

/// Unit coverage for the parts of the subscription path that don't need the CLI installed.
/// The real end-to-end contract check lives in `ClaudeCodeCLIIntegrationTests`.
final class ClaudeCodeCLIClientTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func makeExecutable(named name: String) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try "#!/bin/sh\necho hi\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    /// A configured path must win over the built-in search list, so a non-standard install
    /// can be pointed at from Settings.
    func testExplicitPathTakesPrecedence() throws {
        let custom = try makeExecutable(named: "claude")
        XCTAssertEqual(ClaudeCodeCLIClient.locate(extraPath: custom.path), custom)
    }

    /// An empty or whitespace-only Settings field must fall through to the search list
    /// rather than being treated as a path (which would resolve to nothing).
    func testBlankExplicitPathFallsThroughToSearch() {
        let blank = ClaudeCodeCLIClient.locate(extraPath: "   ")
        XCTAssertEqual(blank, ClaudeCodeCLIClient.locate(extraPath: nil))
    }

    func testNonExecutablePathIsNotAccepted() throws {
        let plain = dir.appendingPathComponent("claude")
        try "not executable".write(to: plain, atomically: true, encoding: .utf8)
        XCTAssertNotEqual(ClaudeCodeCLIClient.locate(extraPath: plain.path), plain)
    }

    /// The search list must be absolute paths. `/usr/bin/env claude` would resolve in a
    /// shell but not in an app launched from Finder, which inherits a minimal PATH — the
    /// exact "works in tests, fails in the built app" trap this list exists to avoid.
    func testSearchPathsAreAbsolute() {
        let paths = ClaudeCodeCLIClient.defaultSearchPaths()
        XCTAssertFalse(paths.isEmpty)
        for url in paths {
            XCTAssertTrue(url.path.hasPrefix("/"), "\(url.path) is not absolute")
            XCTAssertEqual(url.lastPathComponent, "claude")
        }
    }

    // MARK: - Lockdown

    /// Exact list on purpose: dropping any one of these hands a transcript to an agent with
    /// tools, hooks or MCP servers, or leaves a copy of it on disk, and nothing else fails.
    func testArgumentsDisableEverythingButTheModel() {
        XCTAssertEqual(
            ClaudeCodeCLIClient.arguments(model: "m", systemPromptFile: URL(fileURLWithPath: "/p/s.txt")),
            ["-p", "--output-format", "json", "--model", "m",
             "--system-prompt-file", "/p/s.txt",
             "--tools", "", "--strict-mcp-config", "--setting-sources", "",
             "--settings", #"{"permissions":{"deny":["Read"]}}"#,
             "--no-session-persistence"])
    }

    /// The two switches that stop `@/path` mentions in the prompt being replaced by the file.
    /// This pins that the child receives them, on top of an inherited environment. It cannot
    /// show that the CLI honours them: see the type comment for the check that does.
    func testSpawnedProcessGetsBothMentionSwitches() async throws {
        let log = dir.appendingPathComponent("log")
        let script = try makeScript("""
            {
              echo "attachments=$CLAUDE_CODE_DISABLE_ATTACHMENTS"
              echo "home=$HOME"
              echo "path=$PATH"
              while [ $# -gt 0 ]; do
                if [ "$1" = --settings ]; then echo "settings=$2"; fi
                shift
              done
            } > '\(log.path)'
            cat > /dev/null
            echo '{"result":"ok","is_error":false}'
            """)
        _ = try await ClaudeCodeCLIClient(executable: script, timeout: 30).resultText(system: "s", stdin: "t")

        let lines = try String(contentsOf: log, encoding: .utf8).components(separatedBy: "\n")
        let env = ProcessInfo.processInfo.environment
        XCTAssertTrue(lines.contains("attachments=1"))
        XCTAssertTrue(lines.contains(#"settings={"permissions":{"deny":["Read"]}}"#))
        XCTAssertTrue(lines.contains("home=\(try XCTUnwrap(env["HOME"]))"), "subscription login needs HOME")
        XCTAssertTrue(lines.contains("path=\(try XCTUnwrap(env["PATH"]))"))
    }

    /// Only scratch whose owner is gone: another running copy may have a call in flight.
    func testStaleScratchIsRemovedAndNothingElse() throws {
        let fm = FileManager.default
        let dead = "debrief-claude-99999999-\(UUID().uuidString)"   // above macOS's highest pid
        let live = "debrief-claude-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)"
        let others = ["debrief-clau", "other-debrief-claude-99999999-x", "notes.txt"]
        for name in [dead, live] + others {
            let d = dir.appendingPathComponent(name)
            try fm.createDirectory(at: d, withIntermediateDirectories: true)
            try "x".write(to: d.appendingPathComponent("system-prompt.txt"), atomically: true, encoding: .utf8)
        }

        ClaudeCodeCLIClient.removeStaleScratch(in: dir)

        XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: dir.path)), Set([live] + others))
    }

    private func makeScript(_ body: String) throws -> URL {
        let url = try makeExecutable(named: "claude")
        try "#!/bin/sh\n\(body)\n".write(to: url, atomically: false, encoding: .utf8)
        return url
    }

    /// A stand-in CLI records how it was invoked: the prompt arrives in a 0600 file and not in
    /// argv, the working directory is private and empty, and both are gone afterwards.
    func testPromptTravelsInAPrivateFileThatIsRemoved() async throws {
        let log = dir.appendingPathComponent("log")
        let script = try makeScript("""
            while [ $# -gt 0 ]; do
              printf 'arg=%s\\n' "$1" >> '\(log.path)'
              if [ "$1" = --system-prompt-file ]; then f="$2"; fi
              shift
            done
            {
              echo "prompt=$(cat "$f")"
              echo "fileMode=$(stat -f %Lp "$f")"
              echo "cwdMode=$(stat -f %Lp .)"
              echo "cwdEntries=$(ls -A | wc -l | tr -d ' ')"
              echo "file=$f"
            } >> '\(log.path)'
            cat > /dev/null
            echo '{"result":"ok","is_error":false}'
            """)
        let result = try await ClaudeCodeCLIClient(executable: script, timeout: 30)
            .resultText(system: "SECRET RUBRIC", stdin: "transcript")

        XCTAssertEqual(result, "ok")
        let lines = try String(contentsOf: log, encoding: .utf8).components(separatedBy: "\n")
        XCTAssertFalse(lines.contains { $0.hasPrefix("arg=") && $0.contains("SECRET") }, "prompt leaked into argv")
        XCTAssertTrue(lines.contains("prompt=SECRET RUBRIC"))
        XCTAssertTrue(lines.contains("fileMode=600"))
        XCTAssertTrue(lines.contains("cwdMode=700"))
        XCTAssertTrue(lines.contains("cwdEntries=0"))
        let file = try XCTUnwrap(lines.first { $0.hasPrefix("file=") }).dropFirst(5)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: URL(fileURLWithPath: String(file)).deletingLastPathComponent().path), "scratch directory left behind")
    }

    /// An older CLI rejects the lockdown flags on stderr. That must reach the user, and must
    /// never turn into a second, unrestricted attempt.
    func testUnknownFlagIsAClearErrorWithNoRetry() async throws {
        let log = dir.appendingPathComponent("calls")
        let script = try makeScript("echo call >> '\(log.path)'; echo \"error: unknown option '--tools'\" >&2; exit 1")
        do {
            _ = try await ClaudeCodeCLIClient(executable: script, timeout: 30).resultText(system: "s", stdin: "t")
            XCTFail("expected the rejected flag to throw")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("claude update"), error.localizedDescription)
            XCTAssertTrue(error.localizedDescription.contains("--tools"), error.localizedDescription)
        }
        XCTAssertEqual(try String(contentsOf: log, encoding: .utf8), "call\n")
    }

    /// Signed out, the CLI exits 1 with nothing on stderr and the reason deep in the stdout
    /// envelope. Field order matches what CLI 2.1.358 printed.
    func testSignedOutReasonIsReadFromTheEnvelope() async throws {
        let usage = String(repeating: #""x":0,"#, count: 120)   // pushes `result` past 500 chars
        let script = try makeScript("""
            cat > /dev/null
            echo '{"duration_api_ms":0,"usage":{\(usage)"speed":"standard"},"is_error":true,"subtype":"success","api_error":"no_credential","result":"Not logged in · Please run /login","type":"result"}'
            exit 1
            """)
        do {
            _ = try await ClaudeCodeCLIClient(executable: script, timeout: 30).resultText(system: "s", stdin: "t")
            XCTFail("expected a non-zero exit to throw")
        } catch {
            XCTAssertEqual(error as? ClaudeError, .cliFailed("exit 1: Not logged in · Please run /login"))
        }
    }

    func testRawStdoutIsNeverShownOnFailure() async throws {
        for (body, expected) in [("echo '{\"truncated'; exit 2", "exit 2"),
                                 ("echo '{\"truncated'; echo why >&2; exit 2", "exit 2: why"),
                                 ("echo '{\"result\":\"\"}'; echo why >&2; exit 2", "exit 2: why")] {
            let script = try makeScript("cat > /dev/null; " + body)
            do {
                _ = try await ClaudeCodeCLIClient(executable: script, timeout: 30).resultText(system: "s", stdin: "t")
                XCTFail("expected a non-zero exit to throw")
            } catch {
                XCTAssertEqual(error as? ClaudeError, .cliFailed(expected), body)
            }
        }
    }

    // MARK: - Process plumbing
    //
    // Driven with /bin/cat rather than the real CLI: it echoes stdin to stdout, so one
    // payload exercises both directions of the pipe with no subscription quota spent.

    /// A pipe holds ~64KB. An interview transcript routinely exceeds that, so both the write
    /// and the read must be able to outrun the buffer:
    ///  - writing inline on the caller's thread blocks once the buffer fills, and would hang
    ///    before the timeout is armed;
    ///  - reading only after exit deadlocks the child, which blocks writing output nobody is
    ///    draining.
    /// A regression in either shows up here as a hang or a short read, not a wrong value.
    func testPayloadLargerThanThePipeBufferSurvivesBothDirections() async throws {
        let big = String(repeating: "abcdefghij", count: 40_000)  // ~400KB, ~6x the buffer
        let client = ClaudeCodeCLIClient(executable: URL(fileURLWithPath: "/bin/cat"), timeout: 60)

        let out = try await client.run(arguments: [], stdin: big)

        XCTAssertEqual(out.count, big.utf8.count, "output truncated — a pipe read was lost")
        XCTAssertEqual(String(data: out, encoding: .utf8), big)
    }

    /// A non-zero exit must surface as an error rather than being reported as an empty
    /// success, which would decode to "no debrief" instead of a retryable failure.
    func testNonZeroExitIsAnError() async throws {
        let client = ClaudeCodeCLIClient(executable: URL(fileURLWithPath: "/bin/sh"), timeout: 60)
        do {
            _ = try await client.run(arguments: ["-c", "exit 3"], stdin: "")
            XCTFail("expected a non-zero exit to throw")
        } catch {
            // Expected — the specific error type isn't the contract, failing is.
        }
    }

    /// A wedged CLI must not hang finalize forever.
    func testTimeoutTerminatesAHungProcess() async throws {
        let client = ClaudeCodeCLIClient(executable: URL(fileURLWithPath: "/bin/sh"), timeout: 1)
        let started = Date()
        do {
            _ = try await client.run(arguments: ["-c", "sleep 30"], stdin: "")
            XCTFail("expected the timeout to terminate the process")
        } catch {
            XCTAssertLessThan(Date().timeIntervalSince(started), 20, "timeout did not fire")
        }
    }

    /// The CLI path reuses the same prose contract as the local-model path. If the model
    /// returns the wrong dimension keys there is no schema to catch it, so this check is
    /// the only thing standing between a bad response and a debrief scored on the wrong
    /// dimensions.
    func testDecodeRejectsWrongDimensionKeys() throws {
        let payload = """
            {"prose_debrief": "A real debrief.", "scores": {"not_a_real_dimension": 3},
             "advancement": "lean_yes", "advancement_rationale": "ok",
             "weakness_tags": [], "highlights": [], "action_items": [], "process_notes": []}
            """
        XCTAssertThrowsError(
            try OpenAICompatibleClient.decodeCoaching(from: payload,
                                                      dimensions: ["structure", "conciseness"]))
    }

    func testDecodeAcceptsExactDimensionKeys() throws {
        let payload = """
            Sure, here's the debrief:
            {"prose_debrief": "A real debrief.", "scores": {"structure": 2, "conciseness": 4},
             "advancement": "lean_yes", "advancement_rationale": "ok",
             "weakness_tags": [], "highlights": [], "action_items": [], "process_notes": []}
            """
        let result = try OpenAICompatibleClient.decodeCoaching(
            from: payload, dimensions: ["structure", "conciseness"])
        XCTAssertEqual(result.scores["structure"], 2)
        XCTAssertEqual(result.scores["conciseness"], 4)
    }
}
