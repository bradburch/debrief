import XCTest
@testable import CoachingEngine

final class MockURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) -> (Int, Data))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let (status, data) = Self.handler!(request)
        let response = HTTPURLResponse(url: request.url!, statusCode: status,
                                       httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class ClaudeClientTests: XCTestCase {
    func makeClient() -> AnthropicClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        return AnthropicClient(apiKey: "test-key", session: URLSession(configuration: config))
    }

    static let dims = ["answer_relevance", "structure", "conciseness", "questions_asked"]

    static let goodPayload = """
    {"prose_debrief":"Good interview.","scores":{"answer_relevance":4,"structure":2,"conciseness":3,"questions_asked":4},
     "advancement":"lean_yes","advancement_rationale":"Recovered well after the hint.",
     "weakness_tags":["rambling_intro"],"highlights":[{"t":"00:14:22","note":"Strong recovery"}],
     "action_items":["Prep a 90 second intro"],"process_notes":[]}
    """

    func envelope(text: String, stopReason: String = "end_turn") -> Data {
        let obj: [String: Any] = [
            "content": [["type": "text", "text": text]],
            "stop_reason": stopReason,
        ]
        return try! JSONSerialization.data(withJSONObject: obj)
    }

    func testParsesStructuredResponse() async throws {
        MockURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.absoluteString, "https://api.anthropic.com/v1/messages")
            XCTAssertEqual(request.value(forHTTPHeaderField: "x-api-key"), "test-key")
            XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-version"), "2023-06-01")
            // Verify the request body carries model + structured output config.
            let body = try! JSONSerialization.jsonObject(with: request.bodyData()) as! [String: Any]
            XCTAssertEqual(body["model"] as? String, "claude-opus-5-6")
            XCTAssertNotNil((body["output_config"] as? [String: Any])?["format"])
            return (200, self.envelope(text: Self.goodPayload))
        }
        let result = try await makeClient().generateCoaching(systemPrompt: "coach", userMessage: "transcript", dimensions: Self.dims)
        XCTAssertEqual(result.proseDebrief, "Good interview.")
        XCTAssertEqual(result.scores["structure"], 2)
        XCTAssertEqual(result.weaknessTags, ["rambling_intro"])
        XCTAssertEqual(result.highlights.first?.t, "00:14:22")
        XCTAssertEqual(result.overallScore, 3.25, accuracy: 0.001)
    }

    func testChatSendsHistoryWithoutSchemaAndReturnsText() async throws {
        MockURLProtocol.handler = { request in
            let body = try! JSONSerialization.jsonObject(with: request.bodyData()) as! [String: Any]
            XCTAssertEqual(body["system"] as? String, "ctx")
            XCTAssertNil(body["output_config"], "chat is free text — no JSON schema")
            let msgs = body["messages"] as! [[String: String]]
            XCTAssertEqual(msgs.map { $0["role"]! }, ["user", "assistant", "user"])
            XCTAssertEqual(msgs.last?["content"], "and next steps?")
            return (200, self.envelope(text: "A panel next week."))
        }
        let reply = try await makeClient().chat(system: "ctx", messages: [
            ChatMessage(role: .user, content: "hi"), ChatMessage(role: .assistant, content: "hello"),
            ChatMessage(role: .user, content: "and next steps?"),
        ])
        XCTAssertEqual(reply, "A panel next week.")
    }

    func testRefusalThrows() async {
        MockURLProtocol.handler = { _ in (200, self.envelope(text: "", stopReason: "refusal")) }
        do {
            _ = try await makeClient().generateCoaching(systemPrompt: "s", userMessage: "u", dimensions: Self.dims)
            XCTFail("expected throw")
        } catch let e as ClaudeError { XCTAssertEqual(e, .refusal) } catch { XCTFail("\(error)") }
    }

    func testHTTPErrorThrows() async {
        MockURLProtocol.handler = { _ in (429, Data("rate limited".utf8)) }
        do {
            _ = try await makeClient().generateCoaching(systemPrompt: "s", userMessage: "u", dimensions: Self.dims)
            XCTFail("expected throw")
        } catch let e as ClaudeError {
            XCTAssertEqual(e, .httpStatus(429, body: "rate limited"))
        } catch { XCTFail("\(error)") }
    }

    func testMaxTokensThrowsTruncated() async {
        MockURLProtocol.handler = { _ in (200, self.envelope(text: "{", stopReason: "max_tokens")) }
        do {
            _ = try await makeClient().generateCoaching(systemPrompt: "s", userMessage: "u", dimensions: Self.dims)
            XCTFail("expected throw")
        } catch let e as ClaudeError { XCTAssertEqual(e, .truncated) } catch { XCTFail("\(error)") }
    }

    /// On Claude 5.6 an earlier text block can hold unfinished JSON; the answer is the last one.
    func testCoachingReadsLastTextBlock() async throws {
        MockURLProtocol.handler = { _ in
            (200, try! JSONSerialization.data(withJSONObject: [
                "content": [["type": "text", "text": #"{"prose_debrief":"Goo"#], ["type": "text", "text": Self.goodPayload]],
                "stop_reason": "end_turn",
            ] as [String: Any]))
        }
        let result = try await makeClient().generateCoaching(systemPrompt: "s", userMessage: "u", dimensions: Self.dims)
        XCTAssertEqual(result.proseDebrief, "Good interview.")
    }

    /// The mismatched response is discarded even though its text would decode.
    func testSchemaEnforcementFailureIsDiscardedAndResentOnce() async throws {
        nonisolated(unsafe) var calls = 0
        MockURLProtocol.handler = { _ in
            calls += 1
            return calls == 1
                ? (200, self.envelope(text: Self.goodPayload.replacingOccurrences(of: "Good", with: "Discarded"),
                                      stopReason: "schema_enforcement_failed"))
                : (200, self.envelope(text: Self.goodPayload))
        }
        let result = try await makeClient().generateCoaching(systemPrompt: "s", userMessage: "u", dimensions: Self.dims)
        XCTAssertEqual(result.proseDebrief, "Good interview.")
        XCTAssertEqual(calls, 2)
    }

    func testSchemaEnforcementFailureGivesUpAfterOneResend() async {
        nonisolated(unsafe) var calls = 0
        MockURLProtocol.handler = { _ in
            calls += 1
            return (200, self.envelope(text: Self.goodPayload, stopReason: "schema_enforcement_failed"))
        }
        do {
            _ = try await makeClient().generateCoaching(systemPrompt: "s", userMessage: "u", dimensions: Self.dims)
            XCTFail("expected throw")
        } catch let e as ClaudeError { XCTAssertEqual(e, .schemaEnforcementFailed) } catch { XCTFail("\(error)") }
        XCTAssertEqual(calls, 2, "each attempt bills, so the resend is bounded")
    }

    func testRequestBodyUsesConfiguredModel() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        let client = AnthropicClient(apiKey: "test-key", model: "claude-sonnet-5",
                                     session: URLSession(configuration: config))
        MockURLProtocol.handler = { request in
            let body = try! JSONSerialization.jsonObject(with: request.bodyData()) as! [String: Any]
            XCTAssertEqual(body["model"] as? String, "claude-sonnet-5")
            return (200, self.envelope(text: Self.goodPayload))
        }
        _ = try await client.generateCoaching(systemPrompt: "s", userMessage: "u", dimensions: Self.dims)
    }

    /// The model writes fields in the order the request lists them, so evidence must come before
    /// scores and scores before the verdict — in the raw bytes, which parsing would hide. Apart
    /// from order, the request must be what the plain dictionary would have sent.
    func testSchemaIsSentEvidenceFirstAndOtherwiseUnchanged() async throws {
        for (model, effort) in [("claude-opus-5-6", "high"), ("claude-haiku-4-5-20251001", nil)] {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [MockURLProtocol.self]
            let client = AnthropicClient(apiKey: "k", model: model, session: URLSession(configuration: config))
            nonisolated(unsafe) var sent = Data()
            MockURLProtocol.handler = { sent = $0.bodyData(); return (200, self.envelope(text: Self.goodPayload)) }
            _ = try await client.generateCoaching(systemPrompt: "s", userMessage: "u", dimensions: Self.dims)

            var outputConfig: [String: Any] = ["format": ["type": "json_schema",
                                                          "schema": AnthropicClient.outputSchema(dimensions: Self.dims)]]
            outputConfig["effort"] = effort
            let unordered: [String: Any] = [
                "model": model, "max_tokens": 16000, "thinking": client.thinkingParam, "system": "s",
                "messages": [["role": "user", "content": "u"]], "output_config": outputConfig,
            ]
            XCTAssertEqual(try JSONSerialization.jsonObject(with: sent) as? NSDictionary, unordered as NSDictionary, model)

            let raw = String(decoding: sent, as: UTF8.self)
            func positions(_ keys: [String]) throws -> [String.Index] {
                try keys.map { try XCTUnwrap(raw.range(of: "\"\($0)\":{\"")?.lowerBound, $0) }
            }
            for keys in [["highlights", "process_notes", "scores", "advancement_rationale", "advancement",
                          "weakness_tags", "action_items", "prose_debrief"], Self.dims] {
                let found = try positions(keys)
                XCTAssertEqual(found, found.sorted(), "\(keys) sent out of order: \(raw)")
            }
            XCTAssertEqual(raw.components(separatedBy: #"{"t":{"type":"string"},"note":{"type":"string"}}"#).count - 1, 2)
        }
    }

    /// Dimension keys come from user-editable markdown, and the schema text is built by hand.
    func testSchemaJSONStaysValidForAwkwardKeys() throws {
        let dims = ["quo\"te", "back\\slash}", "new\nline", "properties", "items", "required", "étape"]
        let schema = AnthropicClient.outputSchema(dimensions: dims)
        for order in [AnthropicClient.fieldOrder, ["scores"]] {  // a field left out of the order is still sent
            let text = try AnthropicClient.schemaJSON(schema, order: order)
            XCTAssertEqual(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? NSDictionary, schema as NSDictionary)
        }
        XCTAssertEqual(Set(AnthropicClient.fieldOrder), Set((schema["properties"] as! [String: Any]).keys))
    }

    func testEmptyOrPlaceholderProseIsRejected() async throws {
        for field in ["Good interview.", "Recovered well after the hint."] {
            for filler in ["", " \\n ", "placeholder", " Placeholder "] {
                let payload = Self.goodPayload.replacingOccurrences(of: field, with: filler)
                MockURLProtocol.handler = { _ in (200, self.envelope(text: payload)) }
                do {
                    _ = try await makeClient().generateCoaching(systemPrompt: "s", userMessage: "u", dimensions: Self.dims)
                    XCTFail("accepted \(payload)")
                } catch is DecodingError {} catch { XCTFail("\(error)") }
                // The local-model and CLI clients share this decoder.
                XCTAssertThrowsError(try OpenAICompatibleClient.decodeCoaching(from: payload, dimensions: Self.dims)) {
                    XCTAssertEqual($0 as? ClaudeError, .emptyResponse)
                }
            }
        }
    }

    func testThinkingConfigMatchesModelCapability() async throws {
        func thinking(forModel model: String) async throws -> [String: Any] {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [MockURLProtocol.self]
            let client = AnthropicClient(apiKey: "k", model: model,
                                         session: URLSession(configuration: config))
            var captured: [String: Any] = [:]
            MockURLProtocol.handler = { request in
                let body = try! JSONSerialization.jsonObject(with: request.bodyData()) as! [String: Any]
                captured = body["thinking"] as! [String: Any]
                return (200, self.envelope(text: Self.goodPayload))
            }
            _ = try await client.generateCoaching(systemPrompt: "s", userMessage: "u", dimensions: Self.dims)
            return captured
        }
        // Adaptive-capable 4.6+ models send adaptive thinking.
        let opus = try await thinking(forModel: "claude-opus-5-5")
        let sonnet = try await thinking(forModel: "claude-sonnet-5")
        XCTAssertEqual(opus["type"] as? String, "adaptive")
        XCTAssertEqual(sonnet["type"] as? String, "adaptive")
        // Sonnet 5.5 400s on "disabled" and on budget_tokens; adaptive is its only on-mode.
        let sonnet55 = try await thinking(forModel: "claude-sonnet-5-5")
        XCTAssertEqual(sonnet55["type"] as? String, "adaptive")
        for current in ["claude-opus-5-6", "claude-sonnet-5-6", "claude-fable-5-2"] {
            let config = try await thinking(forModel: current)
            XCTAssertEqual(config["type"] as? String, "adaptive", current)
        }
        // Haiku 4.5 rejects adaptive (400); it must get enabled + a budget under max_tokens.
        let haiku = try await thinking(forModel: "claude-haiku-4-5-20251001")
        XCTAssertEqual(haiku["type"] as? String, "enabled")
        XCTAssertEqual(haiku["budget_tokens"] as? Int, 8000)
        // Haiku 5.5 rejects budget_tokens (400); it takes adaptive like the other 5.x models.
        let haiku55 = try await thinking(forModel: "claude-haiku-5-5")
        XCTAssertEqual(haiku55["type"] as? String, "adaptive")
        XCTAssertNil(haiku55["budget_tokens"])
    }
}

extension URLRequest {
    /// URLProtocol exposes the body only as a stream in some paths; normalize.
    func bodyData() -> Data {
        if let b = httpBody { return b }
        guard let stream = httpBodyStream else { return Data() }
        stream.open(); defer { stream.close() }
        var data = Data()
        let bufSize = 16_384
        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: bufSize)
        defer { buf.deallocate() }
        while stream.hasBytesAvailable {
            let n = stream.read(buf, maxLength: bufSize)
            if n <= 0 { break }
            data.append(buf, count: n)
        }
        return data
    }
}

final class ClaudeClientResponseMetaTests: XCTestCase {
    /// The eval harness prices rows from this callback, so usage and the SERVED model must
    /// arrive — including on a truncated call, which still bills.
    func testOnResponseReportsUsageAndModelEvenWhenTruncated() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        let box = MetaBox()
        let client = AnthropicClient(apiKey: "k", model: "claude-sonnet-5-5",
                                     session: URLSession(configuration: config),
                                     onResponse: { box.meta = $0 })
        MockURLProtocol.handler = { _ in
            let obj: [String: Any] = [
                "model": "claude-sonnet-5-5-20261001", "stop_reason": "max_tokens",
                "content": [["type": "thinking", "thinking": "hmm"], ["type": "text", "text": "{"]],
                "usage": ["input_tokens": 1200, "output_tokens": 480, "cache_read_input_tokens": 7],
            ]
            return (200, try! JSONSerialization.data(withJSONObject: obj))
        }
        do {
            _ = try await client.generateCoaching(systemPrompt: "s", userMessage: "u",
                                                  dimensions: ClaudeClientTests.dims)
            XCTFail("expected truncated")
        } catch let e as ClaudeError { XCTAssertEqual(e, .truncated) }
        let meta = try XCTUnwrap(box.meta)
        XCTAssertEqual(meta.model, "claude-sonnet-5-5-20261001")
        XCTAssertEqual(meta.usage, .init(inputTokens: 1200, outputTokens: 480, cacheReadInputTokens: 7))
        XCTAssertEqual(meta.stopReason, "max_tokens")
        XCTAssertEqual(meta.thinking, "hmm")
        XCTAssertEqual(meta.text, "{")
    }

    /// These reach the screen. Without a description the user sees "ClaudeError error 0", and a
    /// quoted body could echo the request back at them.
    func testEveryErrorIsASentenceAndNeverQuotesTheResponseBody() {
        let codes = [0, 400, 401, 403, 404, 413, 429, 500, 529]
        let errors = codes.map { ClaudeError.httpStatus($0, body: "BODY_MARKER") }
            + [.refusal, .truncated, .schemaEnforcementFailed, .emptyResponse, .chatUnsupported,
               .onlyTranscriptOnlyRounds]
        for error in errors {
            XCTAssertNotNil(error.errorDescription, "\(error)")
            XCTAssertFalse(error.localizedDescription.contains("BODY_MARKER"), "\(error)")
            XCTAssertTrue(error.localizedDescription.hasSuffix("."), "\(error)")
        }
        XCTAssertEqual(ClaudeError.httpStatus(401, body: "").localizedDescription,
                       "The API key was rejected. Check it in Settings.")
    }
}

private final class MetaBox: @unchecked Sendable { var meta: ResponseMeta? }
