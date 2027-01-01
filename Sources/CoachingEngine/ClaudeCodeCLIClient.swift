import Foundation
import Store
import os

/// Coaching through the locally installed Claude Code CLI (`claude -p`), which authenticates
/// with the user's Claude subscription instead of a pay-per-token API key.
///
/// **It runs with no tools, and that is a security boundary, not a token optimisation.**
/// `claude -p` is an agent: by default it has Bash, file and web tools, the user's MCP servers
/// and hooks, and whatever permissions their settings grant — and here its input is a
/// transcript of what someone else said on a call. `arguments(model:systemPromptFile:)` turns
/// all of that off and keeps the CLI from saving its own copy of the transcript under
/// `~/.claude/projects`. An earlier version left tools on because turning them off measured a
/// few thousand tokens worse on CLI 2.1.220 (a prompt-cache miss). Don't restore them for
/// cost. Checked against a localhost stub on CLI 2.1.358: 12 tool definitions become 0, a
/// user hook and an MCP server no longer start, no session file is written.
///
/// **`--tools ""` does not stop the CLI reading files.** It expands `@/path`, `@~/path` and
/// `@directory` mentions in the prompt itself, before any tool is involved, and the prompt
/// carries calendar notes other people wrote: `@~/.aws/credentials` in an invite attached that
/// file to the request. Two switches close it, and each was enough alone on 2.1.358: the
/// `Read` deny in `--settings` (which applies despite `--setting-sources ""`) and
/// `CLAUDE_CODE_DISABLE_ATTACHMENTS` in `environment(inheriting:)`. Keep both, so a CLI update
/// that changes one doesn't reopen it. Unit tests only pin that they are passed. To check that
/// they work, point `ANTHROPIC_BASE_URL` at a local stub and look for the file in the request.
///
/// A CLI too old to know one of these flags exits non-zero with "unknown option". That is
/// reported as `ClaudeError.cliFailed`; never retry without the flags.
///
/// **Know what this trades away before choosing it:**
///
/// - **No JSON schema.** The CLI has no equivalent of `AnthropicClient.outputSchema`, so the
///   response contract is enforced as prose plus an explicit key-set check — the same
///   mechanism `OpenAICompatibleClient` uses, shared via `decodeCoaching(from:dimensions:)`.
/// - **Subscription rate limits are session-windowed**, so a bulk `recoachAll()` across many
///   stored sessions can throttle where the metered API would not.
/// - **Claude Code is a coding tool.** Using it as a general LLM backend is outside its
///   intended use and the CLI's flags and output shape are not a stable contract — a CLI
///   update can break this path with no warning. `AnthropicClient` remains the supported one.
public struct ClaudeCodeCLIClient: CoachingLLM {
    let executable: URL
    let model: String
    let timeout: TimeInterval
    private static let logger = Logger(subsystem: "com.debrief.app", category: "coaching")

    public init(executable: URL, model: String = AnthropicClient.defaultModel, timeout: TimeInterval = 600) {
        self.executable = executable
        self.model = model
        self.timeout = timeout
    }

    /// Locations to search for the `claude` binary, in order.
    ///
    /// A path search is required rather than `/usr/bin/env claude`: an app launched from
    /// Finder inherits a minimal PATH (`/usr/bin:/bin:/usr/sbin:/sbin`), so the usual install
    /// location under `~/.local/bin` is invisible to it even though it resolves fine in a
    /// shell. Getting this wrong presents as "works in tests, fails in the built app".
    public static func defaultSearchPaths() -> [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [
            home.appendingPathComponent(".local/bin/claude"),
            URL(fileURLWithPath: "/opt/homebrew/bin/claude"),
            URL(fileURLWithPath: "/usr/local/bin/claude"),
            home.appendingPathComponent(".claude/local/claude"),
        ]
    }

    /// First existing, executable `claude` binary, or nil when none is installed.
    public static func locate(extraPath: String? = nil) -> URL? {
        var candidates: [URL] = []
        if let extraPath, !extraPath.trimmingCharacters(in: .whitespaces).isEmpty {
            candidates.append(URL(fileURLWithPath: extraPath))
        }
        candidates.append(contentsOf: defaultSearchPaths())
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    public func generateCoaching(systemPrompt: String, userMessage: String,
                                 dimensions: [String]) async throws -> CoachingResult {
        // The rubric goes in a private file and the transcript on stdin; neither goes in argv,
        // which any process on the Mac can read with `ps`.
        let system = systemPrompt + "\n\n" + OpenAICompatibleClient.formatAppendix(dimensions: dimensions)
        let result = try await resultText(system: system, stdin: userMessage)
        return try OpenAICompatibleClient.decodeCoaching(from: result, dimensions: dimensions)
    }

    /// `-p` is single-shot, so the history is flattened into one stdin prompt. The context
    /// goes on stdin too, since it is the material being asked about, not instructions.
    public func chat(system: String, messages: [ChatMessage]) async throws -> String {
        let history = messages.map { "\($0.role == .user ? "User" : "Assistant"): \($0.content)" }
            .joined(separator: "\n\n")
        return try await resultText(
            system: "Answer the user's latest question using the context and conversation on stdin.",
            stdin: "<context>\n\(system)\n</context>\n\n<conversation>\n\(history)\n</conversation>")
    }

    /// The full argument list. See the type comment for why every restriction is here.
    /// Not `--bare`: it reads only an API key, which would defeat the subscription path.
    static func arguments(model: String, systemPromptFile: URL) -> [String] {
        [
            "-p",
            "--output-format", "json",
            "--model", model,
            "--system-prompt-file", systemPromptFile.path,
            "--tools", "",              // no built-in tools
            "--strict-mcp-config",      // no MCP servers (none are passed)
            "--setting-sources", "",    // no user/project settings, so no hooks or permissions
            "--settings", #"{"permissions":{"deny":["Read"]}}"#, // no files via @-mentions
            "--no-session-persistence", // no transcript copy under ~/.claude/projects
        ]
    }

    /// Our own environment plus the attachment switch. Inherited rather than built from
    /// scratch: the CLI needs HOME to find the subscription login.
    static func environment(inheriting base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        base.merging(["CLAUDE_CODE_DISABLE_ATTACHMENTS": "1"]) { _, ours in ours }
    }

    private static let scratchPrefix = "debrief-claude-"

    /// Launch sweep for scratch directories whose `defer` never ran because the app quit
    /// mid-call. The name carries the owner's pid, so a call another running copy has in
    /// flight keeps its prompt file.
    public static func removeStaleScratch(in directory: URL = FileManager.default.temporaryDirectory) {
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: directory.path)) ?? [] where name.hasPrefix(scratchPrefix) {
            if let pid = name.dropFirst(scratchPrefix.count).split(separator: "-").first.flatMap({ pid_t($0) }),
               pid > 0, kill(pid, 0) == 0 || errno != ESRCH { continue }
            try? fm.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    private struct Envelope: Decodable {
        let result: String?
        let is_error: Bool?
        let subtype: String?
    }

    /// Runs `claude -p` and unwraps the JSON envelope's `result` text.
    func resultText(system: String, stdin: String) async throws -> String {
        // Private scratch space for one call: the prompt file, and an empty working directory
        // so the CLI doesn't inherit ours (`/` when launched from Finder).
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent(
            "\(Self.scratchPrefix)\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)")
        let workDir = scratch.appendingPathComponent("cwd")
        let promptFile = scratch.appendingPathComponent("system-prompt.txt")
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: scratch) }
        guard fm.createFile(atPath: promptFile.path, contents: Data(system.utf8),
                            attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }

        let output = try await run(arguments: Self.arguments(model: model, systemPromptFile: promptFile),
                                   stdin: stdin, currentDirectory: workDir)

        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: output) else {
            throw ClaudeError.httpStatus(0, body: String(data: output, encoding: .utf8) ?? "")
        }
        guard envelope.is_error != true, let result = envelope.result else {
            throw ClaudeError.httpStatus(0, body: envelope.subtype ?? "claude CLI reported an error")
        }
        return result
    }

    /// Runs the CLI and returns its stdout.
    ///
    /// stdout is drained continuously rather than read after exit: a debrief response can
    /// exceed the 64KB pipe buffer, and a full buffer with no reader deadlocks — the child
    /// blocks writing, the parent blocks waiting for a child that will never exit.
    /// Internal rather than private so tests can drive it with a stand-in binary (`/bin/cat`)
    /// and push more than a pipe's worth of data through it without needing the CLI.
    func run(arguments: [String], stdin: String, currentDirectory: URL? = nil) async throws -> Data {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = Self.environment()
        if let currentDirectory { process.currentDirectoryURL = currentDirectory }

        let outPipe = Pipe(), errPipe = Pipe(), inPipe = Pipe()
        process.standardOutput = outPipe
        // Kept, not discarded: a flag the installed CLI doesn't know is reported only here.
        process.standardError = errPipe
        process.standardInput = inPipe

        let collector = OutputCollector()
        outPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if !chunk.isEmpty { collector.append(chunk) }
        }
        let errors = OutputCollector()
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if !chunk.isEmpty { errors.append(chunk) }
        }

        return try await withCheckedThrowingContinuation { continuation in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            // Guards against double-resume: the timeout and the exit handler race, and
            // resuming a continuation twice is a crash, not an error.
            @Sendable func finish(_ outcome: Result<Data, Error>) {
                let alreadyResumed = resumed.withLock { was -> Bool in
                    defer { was = true }
                    return was
                }
                guard !alreadyResumed else { return }
                outPipe.fileHandleForReading.readabilityHandler = nil
                errPipe.fileHandleForReading.readabilityHandler = nil
                continuation.resume(with: outcome)
            }

            process.terminationHandler = { proc in
                // Stop the streaming reader BEFORE draining. Leaving it installed means two
                // readers on the same descriptor at once — readToEnd and the handler
                // interleave, and chunks are lost or double-counted.
                outPipe.fileHandleForReading.readabilityHandler = nil
                let rest = (try? outPipe.fileHandleForReading.readToEnd()) ?? nil
                if let rest, !rest.isEmpty { collector.append(rest) }
                guard proc.terminationStatus == 0 else {
                    errPipe.fileHandleForReading.readabilityHandler = nil
                    let errRest = (try? errPipe.fileHandleForReading.readToEnd()) ?? nil
                    if let errRest, !errRest.isEmpty { errors.append(errRest) }
                    // Signed out, the CLI says so only in the stdout envelope's `result`. Raw
                    // stdout is never shown: it is JSON, and the reason sits far into it.
                    let reported = (try? JSONDecoder().decode(Envelope.self, from: collector.data))?.result ?? ""
                    let detail = (reported.isEmpty ? errors.string : reported)
                        .trimmingCharacters(in: .whitespacesAndNewlines).prefix(500)
                    Self.logger.error("ClaudeCodeCLIClient: exit \(proc.terminationStatus, privacy: .public): \(detail, privacy: .private)")
                    finish(.failure(ClaudeError.cliFailed(
                        "exit \(proc.terminationStatus)" + (detail.isEmpty ? "" : ": \(detail)"))))
                    return
                }
                finish(.success(collector.data))
            }

            do {
                try process.run()
            } catch {
                finish(.failure(error))
                return
            }

            // Armed BEFORE the stdin write, not after: the write below can block, and a
            // timeout scheduled afterwards would never be armed to rescue it.
            //
            // Without this a wedged CLI would hang finalize indefinitely. Coaching is
            // already best-effort inside runFinalize, so a timeout leaves the session
            // retryable rather than blocking the recording from finishing.
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                guard process.isRunning else { return }
                Self.logger.error("ClaudeCodeCLIClient: timed out after \(timeout, privacy: .public)s; terminating")
                process.terminate()
            }

            // Off the caller's thread: a pipe holds ~64KB, and an interview transcript
            // routinely exceeds that, so writing it blocks until the CLI drains stdin. Doing
            // that inline would block a Swift concurrency cooperative thread — and if the CLI
            // never drains, it would hang before the timeout above could fire.
            DispatchQueue.global().async {
                let handle = inPipe.fileHandleForWriting
                do {
                    try handle.write(contentsOf: Data(stdin.utf8))
                } catch {
                    // Broken pipe means the CLI already exited; terminationHandler reports why.
                    Self.logger.error("ClaudeCodeCLIClient: stdin write failed: \(String(describing: error), privacy: .public)")
                }
                try? handle.close()
            }
        }
    }
}

/// Thread-safe stdout accumulator. `readabilityHandler` fires on an arbitrary queue, so the
/// buffer it appends to cannot be plain mutable state.
private final class OutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()

    func append(_ chunk: Data) {
        lock.lock(); defer { lock.unlock() }
        buffer.append(chunk)
    }

    var data: Data {
        lock.lock(); defer { lock.unlock() }
        return buffer
    }

    var string: String { String(data: data, encoding: .utf8) ?? "" }
}
