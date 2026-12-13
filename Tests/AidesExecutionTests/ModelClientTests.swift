import Foundation
import Testing
@testable import AidesExecution

struct ModelClientTests {
    @Test func dispatchGuardRunsOnlyAfterValidationAndCanStopTransport() async {
        let checks = RecordedChunks()
        let client = ModelClient(exchange: { _ in throw TestError.unexpectedRequest },
                                 exchangeLines: { _, _ in throw TestError.unexpectedRequest })
            .checkingDispatch {
                await checks.append("checked")
                throw ModelExecutionError.rejected
            }
        await #expect(throws: ModelExecutionError.invalidConfiguration) {
            try await client.generate(request(.openAI, "https://api.openai.com", model: ""))
        }
        #expect(await checks.values.isEmpty)
        await #expect(throws: ModelExecutionError.rejected) {
            try await client.generate(request(.openAI, "https://api.openai.com", apiKey: "example-key"))
        }
        await #expect(throws: ModelExecutionError.rejected) {
            try await client.generateStreaming(request(.stub, "http://127.0.0.1")) { _ in }
        }
        #expect(await checks.values.count == 2)
    }

    @Test func stubCompletesWithoutHTTP() async throws {
        let client = ModelClient { _ in throw TestError.unexpectedRequest }
        let output = try await client.generate(request(.stub, "http://127.0.0.1", maxOutputTokens: 8))

        #expect(output.text == "Test mod")
        #expect(output.inputTokens == nil)
    }

    @Test func trimsOptionalContextBeforeLosingRequiredInput() throws {
        let retainedHistory: [ModelMessage] = [.init(role: .user, text: "Keep this recent question"),
                                             .init(role: .assistant, text: "Keep this recent answer")]
        let oldHistory: [ModelMessage] = [.init(role: .user, text: String(repeating: "x", count: 1_050_000)),
                                         .init(role: .assistant, text: "Old answer")]
        let context = ModelContext(
            applicationInstructions: "Required application instructions",
            preference: .init(text: "默认用中文", revision: 7), history: oldHistory + retainedHistory,
            currentMessage: .init(role: .user, text: "Answer in English."),
            excerpts: [.init(chatID: UUID(), messageID: UUID(), text: "Old fixture excerpt")],
            attachments: [.init(name: "required.txt", text: "Required fixture attachment")]
        )
        let fitted = try context.fittingRequestLimit()
        #expect(fitted.history.map(\.text) == retainedHistory.map(\.text))
        #expect(fitted.excerpts.isEmpty)
        #expect(fitted.attachments.first?.text == "Required fixture attachment")
        #expect(fitted.applicationInstructions == context.applicationInstructions)
        #expect(fitted.currentMessage.text == context.currentMessage.text)
        #expect(fitted.preference?.text == context.preference?.text)

        let tooLarge = ModelContext(applicationInstructions: context.applicationInstructions,
                                    currentMessage: .init(role: .user, text: oldHistory[0].text))
        #expect(throws: ModelExecutionError.inputLimit) { try tooLarge.fittingRequestLimit() }
    }

    @Test func mlxStreamsVisibleChunksWithoutHTTP() async throws {
        let checks = RecordedChunks()
        let chunks = RecordedChunks()
        let local = MLXModelLocation(
            modelID: "fixture", directory: URL(fileURLWithPath: "/private/tmp/aides-model-fixture"),
            supportsImages: false, weightBytes: 1, contextLength: 32_768, keepLoaded: true
        )
        let client = ModelClient(
            exchange: { _ in throw TestError.unexpectedRequest },
            exchangeLines: { _, _ in throw TestError.unexpectedRequest },
            localGenerate: { request, location, receive in
                #expect(await checks.values == ["checked"])
                #expect(request.provider == .mlx)
                #expect(location.contextLength == 32_768)
                #expect(location.keepLoaded)
                #expect(request.apiKey == nil)
                await receive("你好")
                #expect(await chunks.values == ["你好"])
                await receive("！")
                return ModelOutput(text: "你好！", inputTokens: 11, outputTokens: 6)
            }
        ).checkingDispatch { await checks.append("checked") }
        let output = try await client.generateStreaming(ModelRequest(
            provider: .mlx, endpoint: local.directory, model: local.modelID,
            context: ModelContext(applicationInstructions: "Reply locally.",
                                  currentMessage: .init(role: .user, text: "Hello", localOnly: true)),
            localModel: local
        )) { await chunks.append($0) }
        #expect(await chunks.values == ["你好", "！"])
        #expect(output.text == "你好！")
        #expect(output.inputTokens == 11)
        #expect(output.outputTokens == 6)
        #expect(output.networkBytes == 0)
    }

    @Test func openAIUsesStatelessResponses() async throws {
        let client = ModelClient { outbound in
            #expect(outbound.url?.absoluteString == "https://api.openai.com/v1/responses")
            #expect(outbound.value(forHTTPHeaderField: "Authorization") == "Bearer example-key")

            let body = try Self.body(outbound)
            #expect(body["instructions"] as? String == "Project guidelines")
            #expect(body["store"] as? Bool == false)
            #expect(body["max_output_tokens"] as? Int == 40)
            #expect(body["tools"] == nil)
            return fixture("""
                {"status":"completed","output":[{"type":"reasoning"},
                {"type":"message","role":"assistant","content":[{"type":"output_text","text":"First"},
                {"type":"output_text","text":"Second"}]}],
                "usage":{"input_tokens":32,"output_tokens":12}}
                """)
        }

        let output = try await client.generate(request(
            .openAI, "https://api.openai.com/v1/", apiKey: "example-key", maxOutputTokens: 40
        ))

        #expect(output.text == "First\nSecond")
        #expect(output.inputTokens == 32)
        #expect(output.outputTokens == 12)
    }

    @Test func chatGPTPlanUsesOfficialStreamingContract() async throws {
        let chunks = RecordedChunks()
        let client = ModelClient(exchange: { _ in throw TestError.unexpectedRequest }) { outbound, receive in
            #expect(outbound.url?.absoluteString == "https://api.openai.com/v1/responses")
            #expect(outbound.value(forHTTPHeaderField: "Authorization") == "Bearer oauth-fixture")
            let body = try Self.body(outbound)
            #expect(body["stream"] as? Bool == true)
            #expect(body["store"] as? Bool == false)
            #expect(body["max_output_tokens"] == nil)
            try await receive(Data(#"data: {"type":"response.output_text.delta","delta":"你好"}"#.utf8))
            #expect(await chunks.values == ["你好"])
            try await receive(Data(#"data: {"type":"response.completed","response":{"status":"completed","output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"你好"}]}],"usage":{"input_tokens":4,"output_tokens":2}}}"#.utf8))
            return 320
        }
        let output = try await client.generateStreaming(
            request(.chatGPT, "https://api.openai.com/v1", apiKey: "oauth-fixture")
        ) { await chunks.append($0) }
        #expect(output.text == "你好")
        #expect(output.inputTokens == 4)
        #expect(output.outputTokens == 2)
    }

    @Test func chatGPTPlanRejectsAnInterruptedStreamAndSurfacesQuotaErrors() async {
        for (event, expected) in [
            (#"data: {"type":"response.output_text.delta","delta":"Partial"}"#, ModelExecutionError.unavailable),
            (#"data: {"type":"response.failed","response":{"status":"failed","error":{"code":"subscription_sharing_usage_limit_exceeded"}}}"#,
             ModelExecutionError.rateLimited),
            (#"data: {"type":"response.failed","response":{"status":"failed","error":{"code":"context_length_exceeded"}}}"#,
             ModelExecutionError.inputLimit)
        ] {
            let client = ModelClient(exchange: { _ in throw TestError.unexpectedRequest }) { _, receive in
                try await receive(Data(event.utf8))
                return event.utf8.count
            }
            await #expect(throws: expected) {
                try await client.generate(request(.chatGPT, "https://api.openai.com/v1", apiKey: "oauth-fixture"))
            }
        }
    }

    @Test func chatGPTAuthorizationUsesOpenAIRegistrationAndPKCE() throws {
        let address = try ChatGPTPlan.authorizeURL(
            hostID: "urn:uuid:fixture", clientID: nil, redirect: "http://127.0.0.1:8317/auth/callback",
            state: "new-state", nonce: "new-nonce", verifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
        )
        let items = try #require(URLComponents(url: address, resolvingAgainstBaseURL: false)?.queryItems)
        let query = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
        #expect(address.host == "auth.openai.com")
        #expect(query["client_id"] == "dynamic_agent_client")
        #expect(query["code_challenge"] == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        #expect(query["scope"]?.contains("chatgpt.tokens.use.direct") == true)
        #expect(query["nonce"] == "new-nonce")
        #expect(query["state"] == "new-state")
    }

    @Test func chatGPTIdentityRequiresASignedTokenForThisClientAndAttempt() async throws {
        // Signed with a throwaway test key. The fixture has no provider access.
        let token = [
            "eyJhbGciOiJSUzI1NiIsImtpZCI6ImZpeHR1cmUifQ",
            "eyJpc3MiOiJodHRwczovL2F1dGgub3BlbmFpLmNvbSIsImF1ZCI6Im9haWFwcF9maXh0dXJlIiwic3ViIjoidGVzdC1zdWJqZWN0IiwiZXhwIjo0MTAyNDQ0ODAwLCJub25jZSI6ImZpeHR1cmUtbm9uY2UifQ",
            "S5CuMfCUnoJz_x7bl4zlutsKz3cCMYvvLLphAHwILIAdNQQj7uNWsj4Qm3gAArmuJHqmVJlxuf9QRxfYXEM2NswKDhrE8CJkU0gYXhnZTx6SxRtWIVNxrapKRQp4MArDHgLAzOQyo0vASny7DuQTNdPushUA8chKp9KDCTipXv1yKE_qR53KM_FqkWjGibFJRtDOBWOBoaQ1NL1PnDklBZWI5mG9TixTy_VbnOHQc-NMrlndGxhow0Zv4rhZd8uZMi670a9OoP0VPd2Y2AvF22Fwh_m0AxlBFU85xaVyBAS3QVMTKxM1LchVmJuQD0U01fWeKigmvEREnu7dFVqyjQ"
        ].joined(separator: ".")
        let exchange: ModelClient.Exchange = { outbound in
            #expect(outbound.url?.absoluteString == "https://auth.openai.com/.well-known/jwks.json")
            return fixture(#"{"keys":[{"kty":"RSA","kid":"fixture","n":"yKbPzhEyxgrq47G6IwuPYcVgjVx9twdfHucLvjeK_Z-4GplKMWsA8YMtQXq2Bsj9MwUHeY8L13BHdeLwBl_0jTe6bWyCg9JaYU0SPe0ghMx0hVpQ24rtM4lbelXaVyhFjAqtV7bAoPa5oqCOgh78EnxpeRFx6SNETwlgd2kCTBYKlBr2KiT-0-YKNXB8q6oD4fxK9zd06RVdT1PNxxBmjq1IUe3S7WCox_IgLCt3One-kDDVTC2sjzvecUkd2LR_hri2MVXAtl4GnEFw8JmBnP5HntYDvgfK6adH2f-uIV36JpXn-KnWu5hWte0WIq6M7huo_IRkCC816E6KvCSn-w","e":"AQAB"}]}"#)
        }
        let identity = try await ChatGPTPlan.verifyIdentity(
            token, clientID: "oaiapp_fixture", nonce: "fixture-nonce", exchange: exchange
        )
        #expect(identity.subject == "test-subject")
        await #expect(throws: ModelExecutionError.unauthorized) {
            try await ChatGPTPlan.verifyIdentity(
                token, clientID: "oaiapp_wrong", nonce: "fixture-nonce", exchange: exchange
            )
        }
        await #expect(throws: ModelExecutionError.unauthorized) {
            try await ChatGPTPlan.verifyIdentity(
                token, clientID: "oaiapp_fixture", nonce: "wrong-nonce", exchange: exchange
            )
        }
        let tampered = token.split(separator: ".").dropLast().joined(separator: ".") + ".AAAA"
        await #expect(throws: ModelExecutionError.unauthorized) {
            try await ChatGPTPlan.verifyIdentity(
                tampered, clientID: "oaiapp_fixture", nonce: "fixture-nonce", exchange: exchange
            )
        }
    }

    @Test func anthropicReadsTextAndUsage() async throws {
        let client = ModelClient { outbound in
            #expect(outbound.url?.absoluteString == "https://api.anthropic.com/v1/messages")
            #expect(outbound.value(forHTTPHeaderField: "x-api-key") == "example-key")
            #expect(outbound.value(forHTTPHeaderField: "anthropic-version") == "2023-06-01")

            let body = try Self.body(outbound)
            #expect(body["system"] as? String == "Project guidelines")
            #expect(body["max_tokens"] as? Int == 40)
            #expect(body["tools"] == nil)
            return fixture("""
                {"role":"assistant","stop_reason":"end_turn","content":[
                  {"type":"thinking","thinking":"hidden"},{"type":"text","text":"Answer"}],
                 "usage":{"input_tokens":11,"output_tokens":13,
                 "cache_creation_input_tokens":20,"cache_read_input_tokens":30}}
                """)
        }

        let output = try await client.generate(request(
            .anthropic, "https://api.anthropic.com", apiKey: "example-key", maxOutputTokens: 40
        ))

        #expect(output.text == "Answer")
        #expect(output.inputTokens == 61)
        #expect(output.outputTokens == 13)
    }

    @Test(arguments: [
        "http://localhost/v1", "https://127.0.0.1/v1", "http://[::1]/v1",
        "https://api.openai.com.example/v1", "http://api.openai.com/v1",
        "https://api.openai.com:8080/v1", "https://operator@api.openai.com/v1",
        "https://api.openai.com/v1?leak=true", "https://api.openai.com//v1"
    ])
    func rejectsCredentialRedirectByConfiguration(endpoint: String) async {
        let client = ModelClient { _ in throw TestError.unexpectedRequest }

        await #expect(throws: ModelExecutionError.invalidConfiguration) {
            try await client.generate(request(.openAI, endpoint, apiKey: "example-key"))
        }
    }

    @Test func neverTreatsRemoteServicesAsLocal() async {
        let client = ModelClient { _ in throw TestError.unexpectedRequest }

        await #expect(throws: ModelExecutionError.invalidConfiguration) {
            try await client.generate(request(.mlx, "http://192.0.2.1"))
        }
    }

    @Test func sanitizesProviderErrors() async {
        let client = ModelClient { _ in fixture("Private provider error", status: 429) }

        await #expect(throws: ModelExecutionError.rateLimited) {
            try await client.generate(request(.openAI, "https://api.openai.com", apiKey: "example-key"))
        }
    }

    @Test func reportsHttpPayloadOverflowAsAnInputLimit() async {
        let client = ModelClient { _ in fixture("Private provider error", status: 413) }
        await #expect(throws: ModelExecutionError.inputLimit) {
            try await client.generate(request(.openAI, "https://api.openai.com", apiKey: "example-key"))
        }
    }

    @Test func surfacesTruncationBeforeReturningAnIncompleteResult() async {
        let client = ModelClient { _ in
            fixture("""
                {"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},
                 "output":[]}
                """)
        }

        await #expect(throws: ModelExecutionError.outputLimit) {
            try await client.generate(request(.openAI, "https://api.openai.com", apiKey: "example-key"))
        }
    }

    private func request(
        _ provider: ModelProvider,
        _ endpoint: String,
        model: String = "example",
        apiKey: String? = nil,
        maxOutputTokens: Int = 2_048
    ) -> ModelRequest {
        ModelRequest(
            provider: provider,
            endpoint: URL(string: endpoint)!,
            model: model,
            apiKey: apiKey,
            context: ModelContext(applicationInstructions: "Project guidelines",
                                  currentMessage: .init(role: .user, text: "Summarize this project.")),
            maxOutputTokens: maxOutputTokens
        )
    }

    private static func body(_ request: URLRequest) throws -> [String: Any] {
        let data = try #require(request.httpBody)
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}

private enum TestError: Error {
    case unexpectedRequest
}

private func fixture(_ payload: String, status: Int = 200) -> HTTPPayload {
    HTTPPayload(statusCode: status, body: Data(payload.utf8))
}

private actor RecordedChunks {
    private(set) var values: [String] = []

    func append(_ text: String) {
        values.append(text)
    }
}
