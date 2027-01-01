import Foundation
import Store

public protocol CoachingLLM: Sendable {
    /// `dimensions` are the scored keys for this round, parsed from the prompt markdown by
    /// `PromptStore.dimensions(for:)`. They vary by round type, so the response contract is
    /// per-call rather than a constant — implementations must require exactly these keys.
    func generateCoaching(systemPrompt: String, userMessage: String,
                          dimensions: [String]) async throws -> CoachingResult

    /// Plain-text multi-turn chat (the per-company "Ask about" sheet). No schema, no scoring:
    /// `messages` alternate user/assistant and end on a user turn; returns the reply text.
    func chat(system: String, messages: [ChatMessage]) async throws -> String
}

public struct ChatMessage: Sendable, Equatable, Identifiable {
    public enum Role: String, Sendable { case user, assistant }
    public let id = UUID()
    public let role: Role
    public let content: String
    public init(role: Role, content: String) { self.role = role; self.content = content }
    public static func == (a: ChatMessage, b: ChatMessage) -> Bool { a.role == b.role && a.content == b.content }
}

extension CoachingLLM {
    /// Default so test fakes needn't implement chat; all three real clients override it.
    public func chat(system: String, messages: [ChatMessage]) async throws -> String {
        throw ClaudeError.chatUnsupported
    }
}

public enum ClaudeError: Error, Equatable {
    case httpStatus(Int, body: String)
    case refusal
    case truncated
    /// Claude 5.6+: the output never matched the JSON schema, twice in a row.
    case schemaEnforcementFailed
    case emptyResponse
    case chatUnsupported
    /// The `claude` CLI exited non-zero; carries its own message.
    case cliFailed(String)
    /// Company chat was asked about rounds that must never reach an LLM, and no others.
    case onlyTranscriptOnlyRounds
}

/// These reach the screen, so each is a plain sentence. An HTTP error's `body` is never quoted:
/// it is the provider's text and can echo parts of the request.
extension ClaudeError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .cliFailed(let detail) where detail.contains("unknown option"):
            return "The installed Claude Code CLI is too old for Debrief. Run `claude update`, then retry. (\(detail))"
        case .cliFailed(let detail):
            return "The Claude Code CLI failed: \(detail)"
        case .onlyTranscriptOnlyRounds:
            return "These rounds are transcript-only, so they are never sent to an LLM."
        case .httpStatus(let code, _):
            return Self.message(forStatus: code)
        case .refusal:
            return "The model declined to answer. Try again, or pick a different model in Settings."
        case .truncated:
            return "The model’s reply was cut off before it finished. Try again."
        case .schemaEnforcementFailed:
            return "The model’s reply didn’t match the debrief format, twice in a row. Try again."
        case .emptyResponse:
            return "The model didn’t return a usable reply. Try again, or pick a different model in Settings."
        case .chatUnsupported:
            return "The selected provider can’t answer questions."
        }
    }

    private static func message(forStatus code: Int) -> String {
        switch code {
        case 0:  // ClaudeCodeCLIClient: it ran, but reported an error or returned no envelope
            return "The Claude Code CLI returned an error instead of a reply. Check that it is signed in, then try again."
        case 401: return "The API key was rejected. Check it in Settings."
        case 403: return "This API key isn’t allowed to use the selected model. Check both in Settings."
        case 404: return "The model or server address wasn’t found. Check both in Settings."
        case 413: return "The transcript is too long for this model."
        case 429: return "The provider’s rate limit was reached. Wait a few minutes, then try again."
        case 500...: return "The provider had a problem (HTTP \(code)). Try again in a few minutes."
        default: return "The provider rejected the request (HTTP \(code)). Check the model in Settings and your account’s credit."
        }
    }
}

/// What one successful (HTTP 200) Messages API call reported, for callers that measure the
/// call itself — the eval harness (`DebriefEval`). The app never sets `onResponse`.
public struct ResponseMeta: Sendable {
    public struct Usage: Codable, Sendable, Equatable {
        public var inputTokens: Int
        public var outputTokens: Int
        public var cacheReadInputTokens: Int?
        public var cacheCreationInputTokens: Int?
        public init(inputTokens: Int, outputTokens: Int,
                    cacheReadInputTokens: Int? = nil, cacheCreationInputTokens: Int? = nil) {
            self.inputTokens = inputTokens; self.outputTokens = outputTokens
            self.cacheReadInputTokens = cacheReadInputTokens
            self.cacheCreationInputTokens = cacheCreationInputTokens
        }
        enum CodingKeys: String, CodingKey {
            case inputTokens = "input_tokens", outputTokens = "output_tokens"
            case cacheReadInputTokens = "cache_read_input_tokens"
            case cacheCreationInputTokens = "cache_creation_input_tokens"
        }
    }
    /// The model that served the request, from the response — not the one asked for.
    public let model: String
    /// `var` so the eval harness can add up a discarded response and its resend.
    public var usage: Usage
    public let stopReason: String?
    /// Concatenated `thinking` blocks; often empty (5.x models omit thinking text by default).
    public let thinking: String
    /// The text block the caller reads (see `AnthropicClient.send`), nil when there was none.
    public let text: String?
    /// Wall-clock of the single URLSession call that produced this response.
    public let latency: TimeInterval
}

public struct AnthropicClient: CoachingLLM {
    /// Single source of truth for the default model — also referenced by the app's
    /// model setting so the picker default and the client default can't drift apart.
    public static let defaultModel = "claude-opus-5-6"

    let apiKey: String
    let model: String
    let session: URLSession
    let onResponse: (@Sendable (ResponseMeta) -> Void)?

    public init(apiKey: String, model: String = AnthropicClient.defaultModel, session: URLSession = .shared,
                onResponse: (@Sendable (ResponseMeta) -> Void)? = nil) {
        self.apiKey = apiKey
        self.model = model
        self.session = session
        self.onResponse = onResponse
    }

    /// Adaptive thinking is a Claude 4.6+ feature; pre-4.6 models (e.g. Haiku 4.5)
    /// reject it with a 400 and require the older enabled+budget form. Without this
    /// branch, selecting Haiku 4.5 in Settings would fail every debrief. Haiku 5.5 is the
    /// reverse: it 400s on `budget_tokens` and takes adaptive, so match the 4.x family only.
    /// ponytail: prefix match over the one non-adaptive model we offer; extend the
    /// check if older models are added to the picker.
    var thinkingParam: [String: Any] {
        model.hasPrefix("claude-haiku-4")
            ? ["type": "enabled", "budget_tokens": 8000]  // < max_tokens (16000), > 1024 min
            : ["type": "adaptive"]
    }

    /// Opus 5.6, Sonnet 5.6 and Haiku 5.5 default to effort `medium` (Fable 5.2 is `high`), so
    /// pin it or the "best quality" default silently coaches shallower. Haiku 4.5 rejects `effort`.
    /// JSON text rather than a dictionary, because the schema's property order has to survive.
    func outputConfig(dimensions: [String]) throws -> String {
        let schema = try Self.schemaJSON(Self.outputSchema(dimensions: dimensions), order: Self.fieldOrder)
        let effort = model.hasPrefix("claude-haiku-4") ? "" : #","effort":"high""#
        return #"{"format":{"type":"json_schema","schema":\#(schema)}\#(effort)}"#
    }

    /// The order a debrief is written in: evidence, then scores, then the verdict they lead to.
    /// The Messages API emits required properties in the order the schema's `properties` lists
    /// them, and a Swift dictionary lists them at random, so the verdict could be written before
    /// any of the reasoning for it. `OpenAICompatibleClient.formatAppendix` shows the same order.
    static let fieldOrder = ["highlights", "process_notes", "scores", "advancement_rationale",
                             "advancement", "weakness_tags", "action_items", "prose_debrief"]

    /// `schema` as JSON text with every `properties` object in a fixed order: `order` at the top
    /// level, and the schema's own `required` list below it (the round's dimensions; `t`, `note`).
    /// A property missing from the order goes last instead of being left out.
    static func schemaJSON(_ schema: [String: Any], order: [String]? = nil) throws -> String {
        let order = order ?? schema["required"] as? [String] ?? []
        func rank(_ name: String) -> Int { order.firstIndex(of: name) ?? order.count }
        func text(_ value: Any) throws -> String {
            String(decoding: try JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed),
                   as: UTF8.self)
        }
        func object(_ names: [String], _ member: (String) throws -> String) throws -> String {
            "{" + (try names.map { "\(try text($0)):\(try member($0))" }).joined(separator: ",") + "}"
        }
        return try object(schema.keys.sorted()) { key in
            if key == "properties", let properties = schema[key] as? [String: [String: Any]] {
                let names = properties.keys.sorted { (rank($0), $0) < (rank($1), $1) }
                return try object(names) { try schemaJSON(properties[$0]!) }
            }
            if let items = schema[key] as? [String: Any] { return try schemaJSON(items) }
            return try text(schema[key]!)
        }
    }

    /// JSON schema for structured outputs: guarantees the response text is a single
    /// valid JSON object decodable as CoachingResult. Built per call because the scored
    /// dimensions differ by round type — `additionalProperties: false` plus an exhaustive
    /// `required` is what forces the model to score this round's dimensions and no others.
    /// Public so the eval harness can hash the exact contract a run was graded against.
    public static func outputSchema(dimensions: [String]) -> [String: Any] {
        var scoreProps: [String: Any] = [:]
        for key in dimensions {
            // No minimum/maximum: the API rejects range keywords on integer types with a 400
            // ("For 'integer' type, properties maximum, minimum are not supported"). The 1-5
            // range is carried by the band definitions in base.md instead.
            scoreProps[key] = ["type": "integer"]
        }
        return [
            "type": "object",
            "properties": [
                "prose_debrief": ["type": "string"],
                "scores": [
                    "type": "object",
                    "properties": scoreProps,
                    "required": dimensions,
                    "additionalProperties": false,
                ],
                // Enum-constrained so the verdict can never arrive as free prose, and
                // ordered worst→best so the model reads it as an ordinal scale.
                "advancement": ["type": "string", "enum": Advancement.allCases.map(\.rawValue)],
                "advancement_rationale": ["type": "string"],
                "weakness_tags": ["type": "array", "items": ["type": "string"]],
                // No minItems: base.md requires 3-5 highlights, but the API refuses to enforce
                // it. Tried "minItems": 3 against the real Messages API (2026-08-15) and got a
                // 400 — "For 'array' type, 'minItems' values other than 0 or 1 are not
                // supported". Same family as the minimum/maximum ban on integers above: the
                // count lives in the prompt text only, and nothing downstream fails a debrief
                // that comes back with two.
                "highlights": [
                    "type": "array",
                    "items": [
                        "type": "object",
                        "properties": ["t": ["type": "string"], "note": ["type": "string"]],
                        "required": ["t", "note"],
                        "additionalProperties": false,
                    ],
                ],
                "action_items": ["type": "array", "items": ["type": "string"]],
                "process_notes": [
                    "type": "array",
                    "items": [
                        "type": "object",
                        "properties": ["t": ["type": "string"], "note": ["type": "string"]],
                        "required": ["t", "note"],
                        "additionalProperties": false,
                    ],
                ],
            ],
            // process_notes is required-but-may-be-empty: making it optional invites the model
            // to omit it silently, which is indistinguishable from "the topic never came up".
            "required": ["prose_debrief", "scores", "advancement", "advancement_rationale",
                         "weakness_tags", "highlights", "action_items", "process_notes"],
            "additionalProperties": false,
        ]
    }

    public func generateCoaching(systemPrompt: String, userMessage: String,
                                 dimensions: [String]) async throws -> CoachingResult {
        let body: [String: Any] = [
            "model": model,
            "max_tokens": 16000,
            "thinking": thinkingParam,
            "system": systemPrompt,
            "messages": [["role": "user", "content": userMessage]],
        ]
        let outputConfig = try outputConfig(dimensions: dimensions)
        let text: String
        do { text = try await send(body, outputConfig: outputConfig) } catch ClaudeError.schemaEnforcementFailed {
            // The request is valid, so a resend can succeed — but each attempt bills, so only
            // one. A second failure leaves the session retryable, like any other failed debrief.
            text = try await send(body, outputConfig: outputConfig)
        }
        return try JSONDecoder().decode(CoachingResult.self, from: Data(text.utf8))
    }

    public func chat(system: String, messages: [ChatMessage]) async throws -> String {
        try await send([
            "model": model,
            "max_tokens": 16000,
            "thinking": thinkingParam,
            "system": system,
            "messages": messages.map { ["role": $0.role.rawValue, "content": $0.content] },
        ])
    }

    /// POSTs a Messages API body and returns one non-empty text block: the last for schema
    /// requests (those with an `outputConfig`, which is JSON text), because on Claude 5.6 an
    /// earlier block can hold unfinished JSON; the first for chat.
    func send(_ body: [String: Any], outputConfig: String? = nil) async throws -> String {
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 300
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        var payload = try JSONSerialization.data(withJSONObject: body)
        if let outputConfig {
            payload.removeLast()  // the closing brace: `body` always has members, so a comma follows
            payload.append(Data(",\"output_config\":\(outputConfig)}".utf8))
        }
        request.httpBody = payload

        let started = Date()
        let (data, response) = try await session.data(for: request)
        let latency = Date().timeIntervalSince(started)
        let http = response as! HTTPURLResponse
        guard http.statusCode == 200 else {
            throw ClaudeError.httpStatus(http.statusCode, body: String(data: data, encoding: .utf8) ?? "")
        }

        struct Envelope: Decodable {
            struct Block: Decodable { let type: String; let text: String?; let thinking: String? }
            let content: [Block]
            let stop_reason: String?
            let model: String?
            let usage: ResponseMeta.Usage?
        }
        let envelope = try JSONDecoder().decode(Envelope.self, from: data)
        let texts = envelope.content.filter { $0.type == "text" }.compactMap(\.text).filter { !$0.isEmpty }
        let text = outputConfig != nil ? texts.last : texts.first
        // Before the refusal/truncation throws, so a clipped or refused call still reports
        // what it billed.
        onResponse?(ResponseMeta(
            model: envelope.model ?? "",
            usage: envelope.usage ?? .init(inputTokens: 0, outputTokens: 0),
            stopReason: envelope.stop_reason,
            thinking: envelope.content.compactMap { $0.type == "thinking" ? $0.thinking : nil }.joined(separator: "\n\n"),
            text: text, latency: latency))
        switch envelope.stop_reason {
        case "refusal": throw ClaudeError.refusal
        case "max_tokens": throw ClaudeError.truncated
        case "schema_enforcement_failed": throw ClaudeError.schemaEnforcementFailed
        default: break
        }
        guard let text else { throw ClaudeError.emptyResponse }
        return text
    }
}
