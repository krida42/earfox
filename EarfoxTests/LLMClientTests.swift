import Foundation
import Testing
@testable import Earfox

/// Clients LLM (Anthropic, OpenAI, DeepSeek) contre un faux réseau : forme des requêtes, lecture des
/// réponses, erreurs, réessais et annulation. Aucun appel réel ici (voir `LLMLiveTests`).
@Suite("Clients LLM", .timeLimit(.minutes(1)))
nonisolated struct LLMClientTests {
    static let anthropicKey = "sk-ant-test-SECRET-0123456789"
    static let openAIKey = "sk-proj-test-SECRET-0123456789"
    static let deepSeekKey = "sk-deepseek-test-SECRET-0123456789"

    /// Réessais quasi immédiats, pour des tests rapides.
    static let fastRetries = LLMRetryPolicy(maxRetries: 2, baseDelay: 0.01, maxDelay: 0.05)

    static let schema = #"{"type":"object","properties":{"corrections":{"type":"array","items":{"type":"object","properties":{"original":{"type":"string"},"proposition":{"type":"string"}},"required":["original","proposition"],"additionalProperties":false}}},"required":["corrections"],"additionalProperties":false}"#

    static let request = LLMRequest(
        system: "Tu relis une transcription.",
        prompt: "Bonjour, je m'appelle Erfox.",
        maxOutputTokens: 12_000,
        jsonSchema: schema,
        schemaName: "relecture"
    )

    static func model(_ id: String) -> LLMModel { LLMCatalog.model(id: id)! }

    static func anthropic(_ mock: MockLLM, key: String = anthropicKey, retry: LLMRetryPolicy = fastRetries) -> AnthropicClient {
        AnthropicClient(model: model("anthropic/claude-opus-5-5"), apiKey: key, session: mock.session, retryPolicy: retry)
    }

    static func openAI(_ mock: MockLLM, retry: LLMRetryPolicy = fastRetries) -> OpenAICompatibleClient {
        OpenAICompatibleClient(model: model("openAI/gpt-6.2-sol"), flavor: .openAI, apiKey: openAIKey, session: mock.session, retryPolicy: retry)
    }

    static func deepSeek(_ mock: MockLLM) -> OpenAICompatibleClient {
        OpenAICompatibleClient(model: model("deepSeek/deepseek-v4-pro"), flavor: .deepSeek, apiKey: deepSeekKey, session: mock.session, retryPolicy: fastRetries)
    }

    // MARK: - Anthropic : requête

    @Test("Anthropic : URL, en-têtes, corps (modèle, max_tokens, système, message, flux, schéma), rien d'interdit")
    func anthropicRequestShape() async throws {
        let mock = MockLLM([.sse(AnthropicStream.success())])
        _ = try await Self.anthropic(mock).complete(Self.request)

        let request = try #require(mock.requests.first)
        #expect(request.url == URL(string: "https://api.anthropic.com/v1/messages"))
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "x-api-key") == Self.anthropicKey)
        #expect(request.value(forHTTPHeaderField: "anthropic-version") == "2026-10-21")
        #expect(request.value(forHTTPHeaderField: "content-type") == "application/json")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(request.timeoutInterval == 600)

        let body = try mock.json(0)
        #expect(body["model"] as? String == "claude-opus-5-5")
        #expect(body["max_tokens"] as? Int == 12_000)
        #expect(body["system"] as? String == "Tu relis une transcription.")
        #expect(body["stream"] as? Bool == true)
        let messages = try #require(body["messages"] as? [[String: Any]])
        #expect(messages.count == 1)
        #expect(messages[0]["role"] as? String == "user")
        #expect(messages[0]["content"] as? String == "Bonjour, je m'appelle Erfox.")

        let format = try #require((body["output_config"] as? [String: Any])?["format"] as? [String: Any])
        #expect(format["type"] as? String == "json_schema")
        let schema = try #require(format["schema"] as? NSDictionary)
        let expected = try #require(try JSONSerialization.jsonObject(with: Data(Self.schema.utf8)) as? NSDictionary)
        #expect(schema == expected)

        // Ni réflexion (toujours active sur Opus 5.5), ni échantillonnage (refusés), ni autre clé.
        for forbidden in ["thinking", "temperature", "top_p", "top_k", "budget_tokens"] {
            #expect(body[forbidden] == nil, "\(forbidden) ne doit pas être envoyé")
        }
        #expect(Set(body.keys) == ["model", "max_tokens", "system", "messages", "stream", "output_config"])
    }

    @Test("Anthropic : texte libre sans schéma, consigne vide omise")
    func anthropicFreeText() throws {
        let body = try AnthropicClient.body(for: LLMRequest(system: "", prompt: "Salut"), modelID: "claude-haiku-5-5")
        #expect(body["output_config"] == nil)
        #expect(body["system"] == nil)
        #expect(body["max_tokens"] as? Int == 16_000)
        #expect(body["model"] as? String == "claude-haiku-5-5")
    }

    @Test("Schéma JSON invalide : erreur avant tout envoi")
    func rejectsInvalidSchema() async {
        let mock = MockLLM([.sse(AnthropicStream.success())])
        let request = LLMRequest(system: "", prompt: "x", jsonSchema: "pas du json")
        await #expect(throws: LLMError.self) { try await Self.anthropic(mock).complete(request) }
        #expect(mock.requests.isEmpty)
    }

    @Test("Clé absente : erreur claire, aucune requête")
    func missingKey() async {
        let mock = MockLLM([.sse(AnthropicStream.success())])
        await #expect(throws: LLMError.missingAPIKey(.anthropic)) {
            try await Self.anthropic(mock, key: "  ").complete(Self.request)
        }
        let openAI = OpenAICompatibleClient(model: Self.model("openAI/gpt-6.2-sol"), flavor: .openAI, apiKey: "", session: mock.session)
        await #expect(throws: LLMError.missingAPIKey(.openAI)) { try await openAI.complete(Self.request) }
        #expect(mock.requests.isEmpty)
    }

    // MARK: - Anthropic : réponse en flux

    @Test("Anthropic : réflexion ignorée, texte des blocs assemblé (flux découpé n'importe où), usage")
    func anthropicReadsStream() async throws {
        let mock = MockLLM([.sse(AnthropicStream.success(), chunkSize: 17)])
        let response = try await Self.anthropic(mock).complete(Self.request)
        #expect(response.text == #"{"corrections": [{"original": "Erfox", "proposition": "Earfox — réécouté"}]}"#)
        #expect(!response.text.contains("réfléchis"))
        // 120 jetons + 30 lus dans le cache.
        #expect(response.inputTokens == 150)
        #expect(response.outputTokens == 245)
    }

    @Test("Anthropic : refus → .refused, coupure → .truncated")
    func anthropicStopReasons() async {
        let refused = MockLLM([.sse(AnthropicStream.success(stopReason: "refusal"))])
        await #expect(throws: LLMError.refused) { try await Self.anthropic(refused).complete(Self.request) }

        let truncated = MockLLM([.sse(AnthropicStream.success(stopReason: "max_tokens"))])
        await #expect(throws: LLMError.truncated) { try await Self.anthropic(truncated).complete(Self.request) }
        #expect(truncated.requests.count == 1)
    }

    @Test("Anthropic : réponse non conforme au schéma (Claude 5.6) → jetée, puis la demande est relancée")
    func anthropicSchemaFailure() async throws {
        let failed = AnthropicStream.success(stopReason: "schema_enforcement_failed", texts: ["{"])
        let mock = MockLLM([.sse(failed), .sse(AnthropicStream.success())])
        #expect(try await Self.anthropic(mock).complete(Self.request).text.contains("Earfox"))
        #expect(mock.requests.count == 2)

        let always = MockLLM([.sse(failed), .sse(failed), .sse(failed)])
        await #expect(throws: LLMError.invalidResponse(String(localized: "fin de réponse inattendue (schema_enforcement_failed)"))) {
            try await Self.anthropic(always).complete(Self.request)
        }
        #expect(always.requests.count == 3)
    }

    @Test("Anthropic : refus, coupure, autre fin, texte vide → jamais un faux succès")
    func anthropicUnexpectedEndings() async {
        let toolUse = MockLLM([.sse(AnthropicStream.success(stopReason: "tool_use"))])
        await #expect(throws: LLMError.invalidResponse(String(localized: "fin de réponse inattendue (tool_use)"))) {
            try await Self.anthropic(toolUse).complete(Self.request)
        }

        var noReason = AnthropicStream.success()
        noReason[noReason.count - 2] = ("message_delta", #"{"type": "message_delta", "delta": {"stop_sequence": null}, "usage": {"output_tokens": 245}}"#)
        let missing = MockLLM([.sse(noReason)])
        await #expect(throws: LLMError.self) { try await Self.anthropic(missing).complete(Self.request) }

        let empty = MockLLM([.sse(AnthropicStream.success(texts: ["", "  \n"]))])
        await #expect(throws: LLMError.invalidResponse(String(localized: "réponse vide"))) {
            try await Self.anthropic(empty).complete(Self.request)
        }
        #expect(empty.requests.count == 1)
    }

    @Test("Anthropic : flux coupé avant message_stop → nouvel essai, puis succès ; sinon erreur réseau")
    func anthropicInterruptedStream() async throws {
        let cut = Array(AnthropicStream.success().dropLast())
        let mock = MockLLM([.sse(cut), .sse(AnthropicStream.success())])
        let response = try await Self.anthropic(mock).complete(Self.request)
        #expect(response.text.contains("Earfox"))
        #expect(mock.requests.count == 2)

        let alwaysCut = MockLLM([.sse(cut)])
        await #expect(throws: LLMHTTP.connectionLost(.anthropic)) {
            try await Self.anthropic(alwaysCut).complete(Self.request)
        }
        #expect(alwaysCut.requests.count == 3)
    }

    @Test("Anthropic : U+2028, U+2029 et U+0085 dans le texte ne coupent pas la ligne SSE ; CRLF accepté")
    func anthropicKeepsUnicodeSeparators() async throws {
        let text = "ligne\u{2028}suite\u{2029}fin\u{0085}ok"
        let reply = MockReply.sse(AnthropicStream.success(texts: [text]), chunkSize: 5)
        // Les caractères sont bruts dans le flux (U+2028 = E2 80 A8), pas échappés en  .
        #expect(reply.chunks.reduce(Data(), +).range(of: Data([0xE2, 0x80, 0xA8])) != nil)
        let mock = MockLLM([reply])
        let response = try await Self.anthropic(mock).complete(Self.request)
        #expect(response.text == text)

        var splitter = SSELineSplitter()
        let lines = Array("data: a\r\ndata: b\u{2028}c\nfin".utf8).compactMap { splitter.append($0) } + [splitter.finish()].compactMap { $0 }
        #expect(lines == ["data: a", "data: b\u{2028}c", "fin"])
    }

    @Test("Anthropic : erreur définitive au milieu du flux, sans réessai ni fuite de la clé")
    func anthropicDefinitiveStreamError() async {
        let events = [
            AnthropicStream.messageStart,
            ("error", #"{"type": "error", "error": {"type": "invalid_request_error", "message": "Bad key \#(Self.anthropicKey) in request"}}"#),
        ]
        let mock = MockLLM([.sse(events), .sse(AnthropicStream.success())])
        do {
            _ = try await Self.anthropic(mock).complete(Self.request)
            Issue.record("une erreur était attendue")
        } catch {
            #expect(error as? LLMError == .http(status: 400, message: "Bad key ••• in request"))
            #expect(!error.localizedDescription.contains("SECRET"))
            #expect(!String(reflecting: error).contains("SECRET"))
        }
        #expect(mock.requests.count == 1)

        let billing = MockLLM([.sse([
            AnthropicStream.messageStart,
            ("error", #"{"type": "error", "error": {"type": "billing_error", "message": "Payment required"}}"#),
        ])])
        await #expect(throws: LLMError.noCredit(.anthropic)) { try await Self.anthropic(billing).complete(Self.request) }
        #expect(billing.requests.count == 1)
    }

    @Test("Anthropic : surcharge annoncée dans le flux → nouvel essai, puis succès")
    func anthropicStreamErrorRetried() async throws {
        let overloaded = [
            AnthropicStream.messageStart,
            ("error", #"{"type": "error", "error": {"type": "overloaded_error", "message": "Overloaded"}}"#),
        ]
        let mock = MockLLM([.sse(overloaded), .sse(AnthropicStream.success())])
        let response = try await Self.anthropic(mock).complete(Self.request)
        #expect(response.text.contains("Earfox"))
        #expect(mock.requests.count == 2)
    }

    // MARK: - Réessais et annulation

    @Test("529 puis succès : un seul réessai")
    func retriesOverloadedThenSucceeds() async throws {
        let mock = MockLLM([
            .json(529, #"{"type": "error", "error": {"type": "overloaded_error", "message": "Overloaded"}}"#),
            .sse(AnthropicStream.success()),
        ])
        let response = try await Self.anthropic(mock).complete(Self.request)
        #expect(response.outputTokens == 245)
        #expect(mock.requests.count == 2)
    }

    @Test("400 : pas de réessai, message de l'API gardé")
    func noRetryOnBadRequest() async {
        let mock = MockLLM([
            .json(400, #"{"type": "error", "error": {"type": "invalid_request_error", "message": "max_tokens: 200000 > 128000"}}"#),
            .sse(AnthropicStream.success()),
        ])
        await #expect(throws: LLMError.http(status: 400, message: "max_tokens: 200000 > 128000")) {
            try await Self.anthropic(mock).complete(Self.request)
        }
        #expect(mock.requests.count == 1)
    }

    @Test("Annulation pendant que le service réfléchit : arrêt immédiat")
    func cancelsWhileWaitingForResponse() async throws {
        let mock = MockLLM([.hang])
        let client = Self.anthropic(mock)
        let start = Date()
        let task = Task { try await client.complete(Self.request) }
        try await Task.sleep(for: .milliseconds(300))
        task.cancel()
        let result = await task.result
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(Date().timeIntervalSince(start) < 5)
        #expect(mock.requests.count == 1)
    }

    @Test("Annulation pendant l'attente avant un réessai : pas de nouvel essai")
    func cancelsDuringRetryWait() async throws {
        let mock = MockLLM([.json(529, #"{"type": "error", "error": {"type": "overloaded_error", "message": "Overloaded"}}"#, headers: ["retry-after": "20"])])
        let client = Self.anthropic(mock, retry: .standard)
        let start = Date()
        let task = Task { try await client.complete(Self.request) }
        try await Task.sleep(for: .milliseconds(300))
        task.cancel()
        let result = await task.result
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(Date().timeIntervalSince(start) < 5)
        #expect(mock.requests.count == 1)
    }

    @Test("Attente avant réessai : retry-after jusqu'à 20 s, au-delà pas de réessai ; sinon 2 s puis 4 s")
    func retryDelays() {
        let policy = LLMRetryPolicy.standard
        #expect(policy.maxRetries == 2)
        #expect(policy.delay(retry: 0, retryAfter: 3) == 3)
        #expect(policy.delay(retry: 0, retryAfter: 20) == 20)
        #expect(policy.delay(retry: 0, retryAfter: 120) == nil)
        #expect(policy.delay(retry: 0, retryAfter: nil) == 2)
        #expect(policy.delay(retry: 1, retryAfter: nil) == 4)
        #expect(policy.delay(retry: 5, retryAfter: nil) == 20)
    }

    @Test("retry-after au-delà de 20 s : erreur tout de suite, avec l'attente demandée")
    func longRetryAfterIsNotRetried() async {
        let mock = MockLLM([
            .json(429, #"{"error": {"message": "Rate limit reached.", "type": "requests", "code": "rate_limit_exceeded"}}"#, headers: ["retry-after": "60"]),
            .json(200, OpenAIResponses.success),
        ])
        let start = Date()
        await #expect(throws: LLMError.rateLimited(retryAfter: 60)) {
            try await Self.openAI(mock, retry: .standard).complete(Self.request)
        }
        #expect(mock.requests.count == 1)
        #expect(Date().timeIntervalSince(start) < 5)
    }

    // MARK: - Réseau

    @Test("Coupure réseau puis succès : nouvel essai", arguments: [URLError.Code.networkConnectionLost, .cannotConnectToHost, .cannotFindHost])
    func retriesNetworkFailure(_ code: URLError.Code) async throws {
        let mock = MockLLM([.failure(code), .json(200, OpenAIResponses.success)])
        let response = try await Self.openAI(mock).complete(Self.request)
        #expect(response.text.contains("Earfox"))
        #expect(mock.requests.count == 2)

        let anthropic = MockLLM([.failure(code), .sse(AnthropicStream.success())])
        _ = try await Self.anthropic(anthropic).complete(Self.request)
        #expect(anthropic.requests.count == 2)
    }

    @Test("Coupure au milieu du flux Anthropic puis succès")
    func retriesConnectionLostMidStream() async throws {
        var cut = MockReply.sse(AnthropicStream.success())
        cut.chunks = Array(cut.chunks.prefix(3))
        cut.failsWith = .networkConnectionLost
        let mock = MockLLM([cut, .sse(AnthropicStream.success())])
        let response = try await Self.anthropic(mock).complete(Self.request)
        #expect(response.outputTokens == 245)
        #expect(mock.requests.count == 2)
    }

    @Test("Coupures à répétition : erreur réseau claire, dans LLMError")
    func persistentNetworkFailure() async {
        let mock = MockLLM([.failure(.networkConnectionLost)])
        await #expect(throws: LLMHTTP.connectionLost(.openAI)) { try await Self.openAI(mock).complete(Self.request) }
        #expect(mock.requests.count == 3)
        #expect(LLMHTTP.connectionLost(.openAI).localizedDescription.contains("Connexion perdue avec OpenAI"))
    }

    @Test("Délai dépassé : pas de réessai, erreur réseau")
    func timeoutIsNotRetried() async {
        let mock = MockLLM([.failure(.timedOut), .json(200, OpenAIResponses.success)])
        do {
            _ = try await Self.openAI(mock).complete(Self.request)
            Issue.record("une erreur était attendue")
        } catch {
            guard case .network(let message)? = error as? LLMError else {
                Issue.record("erreur réseau attendue, obtenu \(error)")
                return
            }
            #expect(message.contains("OpenAI"))
        }
        #expect(mock.requests.count == 1)
    }

    @Test("Session par défaut : 10 min d'inactivité, 15 min en tout par essai")
    func defaultSessionLimits() {
        let configuration = LLMHTTP.session.configuration
        #expect(configuration.timeoutIntervalForRequest == 600)
        #expect(configuration.timeoutIntervalForResource == 900)
    }

    @Test("En-têtes retry-after : secondes, millisecondes, date HTTP")
    func parsesRetryAfter() throws {
        func response(_ headers: [String: String]) -> HTTPURLResponse {
            HTTPURLResponse(url: URL(string: "https://example.com")!, statusCode: 429, httpVersion: "HTTP/1.1", headerFields: headers)!
        }
        #expect(LLMHTTP.retryAfter(response(["Retry-After": "7"])) == 7)
        #expect(LLMHTTP.retryAfter(response(["retry-after-ms": "1500", "retry-after": "2"])) == 1.5)
        #expect(LLMHTTP.retryAfter(response([:])) == nil)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        let date = formatter.string(from: Date().addingTimeInterval(30))
        let seconds = try #require(LLMHTTP.retryAfter(response(["Retry-After": date])))
        #expect(seconds > 25 && seconds <= 30)
    }

    // MARK: - Erreurs

    nonisolated struct ErrorCase: Sendable, CustomTestStringConvertible {
        var provider: APIProvider
        var status: Int
        var body: String
        var headers: [String: String] = [:]
        var expected: LLMError
        /// Requêtes envoyées : 3 quand l'erreur est passagère (1 essai + 2 réessais).
        var attempts: Int
        var testDescription: String { "\(provider.displayName) \(status) → \(expected)" }
    }

    static let errorCases: [ErrorCase] = [
        // Anthropic
        ErrorCase(provider: .anthropic, status: 401, body: #"{"type": "error", "error": {"type": "authentication_error", "message": "invalid x-api-key"}}"#,
                  expected: .invalidAPIKey(.anthropic), attempts: 1),
        // 403 : pas une clé refusée (région, droits du compte), le message de l'API est gardé.
        ErrorCase(provider: .anthropic, status: 403, body: #"{"type": "error", "error": {"type": "permission_error", "message": "Request not allowed from this region."}}"#,
                  expected: .http(status: 403, message: "Request not allowed from this region."), attempts: 1),
        ErrorCase(provider: .anthropic, status: 402, body: #"{"type": "error", "error": {"type": "billing_error", "message": "Payment required"}}"#,
                  expected: .noCredit(.anthropic), attempts: 1),
        ErrorCase(provider: .anthropic, status: 400, body: #"{"type": "error", "error": {"type": "invalid_request_error", "message": "Your credit balance is too low to access the Anthropic API. Please go to Plans & Billing to upgrade or purchase credits."}}"#,
                  expected: .noCredit(.anthropic), attempts: 1),
        ErrorCase(provider: .anthropic, status: 429, body: #"{"type": "error", "error": {"type": "rate_limit_error", "message": "Number of request tokens has exceeded your per-minute rate limit"}}"#,
                  headers: ["retry-after": "0.02"], expected: .rateLimited(retryAfter: 0.02), attempts: 3),
        ErrorCase(provider: .anthropic, status: 429, body: #"{"type": "error", "error": {"type": "rate_limit_error", "message": "You have reached your monthly usage limit.", "details": {"error_code": "enforced_spend_limit_reached"}}}"#,
                  expected: .noCredit(.anthropic), attempts: 1),
        ErrorCase(provider: .anthropic, status: 529, body: #"{"type": "error", "error": {"type": "overloaded_error", "message": "Overloaded"}}"#,
                  expected: .unavailable(.anthropic), attempts: 3),
        ErrorCase(provider: .anthropic, status: 500, body: #"{"type": "error", "error": {"type": "api_error", "message": "Internal server error"}}"#,
                  expected: .unavailable(.anthropic), attempts: 3),
        ErrorCase(provider: .anthropic, status: 404, body: #"{"type": "error", "error": {"type": "not_found_error", "message": "model: claude-opus-9"}}"#,
                  expected: .http(status: 404, message: "model: claude-opus-9"), attempts: 1),
        // OpenAI
        ErrorCase(provider: .openAI, status: 401, body: #"{"error": {"message": "Incorrect API key provided: sk-proj-****6789.", "type": "invalid_request_error", "param": null, "code": "invalid_api_key"}}"#,
                  expected: .invalidAPIKey(.openAI), attempts: 1),
        ErrorCase(provider: .openAI, status: 429, body: #"{"error": {"message": "You exceeded your current quota, please check your plan and billing details.", "type": "insufficient_quota", "param": null, "code": "insufficient_quota"}}"#,
                  expected: .noCredit(.openAI), attempts: 1),
        ErrorCase(provider: .openAI, status: 429, body: #"{"error": {"message": "Rate limit reached for gpt-5.5 on tokens per min (TPM). Please try again in 1.5s.", "type": "tokens", "param": null, "code": "rate_limit_exceeded"}}"#,
                  headers: ["retry-after-ms": "20"], expected: .rateLimited(retryAfter: 0.02), attempts: 3),
        // Limite de débit dont le message parle de facturation : reste une limite de débit.
        ErrorCase(provider: .openAI, status: 429, body: #"{"error": {"message": "Rate limit reached for gpt-6.2-sol in organization org-abc on requests per min (RPM): Limit 3. Add a payment method to your account to increase your rate limit. Visit https://platform.openai.com/account/billing to add a payment method.", "type": "requests", "param": null, "code": "rate_limit_exceeded"}}"#,
                  headers: ["retry-after": "0.03"], expected: .rateLimited(retryAfter: 0.03), attempts: 3),
        ErrorCase(provider: .openAI, status: 403, body: #"{"error": {"message": "Country, region, or territory not supported", "type": "request_forbidden", "param": null, "code": "unsupported_country_region_territory"}}"#,
                  expected: .http(status: 403, message: "Country, region, or territory not supported"), attempts: 1),
        ErrorCase(provider: .openAI, status: 503, body: "<html>Service Unavailable</html>",
                  expected: .unavailable(.openAI), attempts: 3),
        ErrorCase(provider: .openAI, status: 400, body: #"{"error": {"message": "Invalid schema for response_format 'relecture': 'required' is missing.", "type": "invalid_request_error", "param": "response_format", "code": null}}"#,
                  expected: .http(status: 400, message: "Invalid schema for response_format 'relecture': 'required' is missing."), attempts: 1),
        // DeepSeek
        ErrorCase(provider: .deepSeek, status: 402, body: #"{"error": {"message": "Insufficient Balance", "type": "unknown_error", "param": null, "code": "invalid_request_error"}}"#,
                  expected: .noCredit(.deepSeek), attempts: 1),
        ErrorCase(provider: .deepSeek, status: 401, body: #"{"error": {"message": "Authentication Fails, Your api key: ****6789 is invalid", "type": "authentication_error", "param": null, "code": "invalid_request_error"}}"#,
                  expected: .invalidAPIKey(.deepSeek), attempts: 1),
        ErrorCase(provider: .deepSeek, status: 503, body: #"{"error": {"message": "The server is overloaded due to high traffic.", "type": "server_error"}}"#,
                  expected: .unavailable(.deepSeek), attempts: 3),
        ErrorCase(provider: .deepSeek, status: 422, body: #"{"error": {"message": "max_tokens must be <= 393216", "type": "invalid_request_error"}}"#,
                  expected: .http(status: 422, message: "max_tokens must be <= 393216"), attempts: 1),
    ]

    @Test("Erreurs HTTP : clé, crédit, débit, panne, autres ; réessais seulement sur les erreurs passagères",
          arguments: errorCases)
    func mapsErrors(_ errorCase: ErrorCase) async {
        let mock = MockLLM([.json(errorCase.status, errorCase.body, headers: errorCase.headers)])
        let client: any LLMClient = switch errorCase.provider {
        case .anthropic: Self.anthropic(mock)
        case .deepSeek: Self.deepSeek(mock)
        default: Self.openAI(mock)
        }
        await #expect(throws: errorCase.expected) { try await client.complete(Self.request) }
        #expect(mock.requests.count == errorCase.attempts)
    }

    @Test("La clé n'apparaît jamais dans un message d'erreur")
    func neverLeaksKey() async {
        let key = Self.openAIKey
        let bodies: [(Int, String)] = [
            (401, #"{"error": {"message": "Incorrect API key provided: \#(key).", "code": "invalid_api_key"}}"#),
            (400, #"{"error": {"message": "Bad header Authorization: Bearer \#(key)", "type": "invalid_request_error"}}"#),
            (403, #"{"error": {"message": "Key \#(key) is not allowed in this region", "type": "request_forbidden"}}"#),
            (409, "Conflict for key \(key)"),
            (418, #"{"error": "key sk-other-ABCDEF123 refused"}"#),
        ]
        for (status, body) in bodies {
            let mock = MockLLM([.json(status, body)])
            do {
                _ = try await Self.openAI(mock).complete(Self.request)
                Issue.record("une erreur était attendue (\(status))")
            } catch {
                let texts = [error.localizedDescription, String(describing: error), String(reflecting: error)]
                for text in texts {
                    #expect(!text.contains(key), "clé visible : \(text)")
                    #expect(!text.contains("SECRET"), "clé visible : \(text)")
                    #expect(!text.contains("ABCDEF123"), "clé visible : \(text)")
                }
            }
        }
        #expect(LLMHTTP.redact("clé \(key) refusée", apiKey: key) == "clé ••• refusée")
    }

    // MARK: - OpenAI

    @Test("OpenAI : URL, Bearer, corps (modèle, messages, max_completion_tokens, json_schema strict), rien d'interdit")
    func openAIRequestShape() async throws {
        let mock = MockLLM([.json(200, OpenAIResponses.success)])
        _ = try await Self.openAI(mock).complete(Self.request)

        let request = try #require(mock.requests.first)
        #expect(request.url == URL(string: "https://api.openai.com/v1/chat/completions"))
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(Self.openAIKey)")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(request.timeoutInterval == 600)

        let body = try mock.json(0)
        #expect(body["model"] as? String == "gpt-6.2-sol")
        #expect(body["max_completion_tokens"] as? Int == 12_000)
        let messages = try #require(body["messages"] as? [[String: Any]])
        #expect(messages.map { $0["role"] as? String } == ["system", "user"])
        #expect(messages[0]["content"] as? String == "Tu relis une transcription.")
        #expect(messages[1]["content"] as? String == "Bonjour, je m'appelle Erfox.")

        let format = try #require(body["response_format"] as? [String: Any])
        #expect(format["type"] as? String == "json_schema")
        let jsonSchema = try #require(format["json_schema"] as? [String: Any])
        #expect(jsonSchema["name"] as? String == "relecture")
        #expect(jsonSchema["strict"] as? Bool == true)
        let expected = try #require(try JSONSerialization.jsonObject(with: Data(Self.schema.utf8)) as? NSDictionary)
        #expect(jsonSchema["schema"] as? NSDictionary == expected)

        for forbidden in ["max_tokens", "temperature", "top_p", "stream", "reasoning_effort"] {
            #expect(body[forbidden] == nil, "\(forbidden) ne doit pas être envoyé")
        }
        #expect(Set(body.keys) == ["model", "messages", "max_completion_tokens", "response_format"])
    }

    @Test("OpenAI : nom de schéma nettoyé, texte libre sans response_format")
    func openAIFreeTextAndSchemaName() throws {
        #expect(OpenAICompatibleClient.schemaName("relecture v2 (é)") == "relecturev2")
        #expect(OpenAICompatibleClient.schemaName("é") == "response")
        #expect(OpenAICompatibleClient.schemaName(String(repeating: "a", count: 80)).count == 64)
        let body = try OpenAICompatibleClient.body(for: LLMRequest(system: "", prompt: "Salut"), modelID: "gpt-5-mini", flavor: .openAI)
        #expect(body["response_format"] == nil)
        #expect((body["messages"] as? [[String: Any]])?.count == 1)
    }

    @Test("OpenAI : réponse lue (texte, usage) ; refus, coupure, filtre, vide")
    func openAIReadsResponse() throws {
        let response = try OpenAICompatibleClient.parse(Data(OpenAIResponses.success.utf8), provider: .openAI)
        #expect(response.text == #"{"corrections": [{"original": "Erfox", "proposition": "Earfox"}]}"#)
        #expect(response.inputTokens == 812)
        #expect(response.outputTokens == 1_204)

        #expect(throws: LLMError.refused) {
            try OpenAICompatibleClient.parse(Data(OpenAIResponses.message(content: nil, refusal: "I'm sorry, I can't help with that.").utf8), provider: .openAI)
        }
        #expect(throws: LLMError.truncated) {
            try OpenAICompatibleClient.parse(Data(OpenAIResponses.message(content: #"{"correc"#, finish: "length").utf8), provider: .openAI)
        }
        #expect(throws: LLMError.refused) {
            try OpenAICompatibleClient.parse(Data(OpenAIResponses.message(content: nil, finish: "content_filter").utf8), provider: .openAI)
        }
        // DeepSeek remplace un JSON raté par des espaces.
        #expect(throws: OpenAICompatibleClient.blankResponse) {
            try OpenAICompatibleClient.parse(Data(OpenAIResponses.message(content: "   \n ").utf8), provider: .deepSeek)
        }
        #expect(throws: LLMError.self) {
            try OpenAICompatibleClient.parse(Data("oups".utf8), provider: .openAI)
        }
    }

    // MARK: - DeepSeek

    @Test("DeepSeek : URL, max_tokens, mode json_object et schéma recopié dans la consigne")
    func deepSeekRequestShape() async throws {
        let reply = OpenAIResponses.message(
            content: #"{"corrections": []}"#,
            reasoning: "Je vérifie chaque mot…"
        )
        let mock = MockLLM([.json(200, reply)])
        let response = try await Self.deepSeek(mock).complete(Self.request)
        // La réflexion (`reasoning_content`) n'est pas gardée.
        #expect(response.text == #"{"corrections": []}"#)

        let request = try #require(mock.requests.first)
        #expect(request.url == URL(string: "https://api.deepseek.com/chat/completions"))
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(Self.deepSeekKey)")

        let body = try mock.json(0)
        #expect(body["model"] as? String == "deepseek-v4-pro")
        // La réflexion entre dans le plafond : 32 000 au moins.
        #expect(body["max_tokens"] as? Int == 32_000)
        #expect(body["max_completion_tokens"] == nil)
        let large = try OpenAICompatibleClient.body(
            for: LLMRequest(system: "", prompt: "x", maxOutputTokens: 50_000), modelID: "deepseek-v4-pro", flavor: .deepSeek
        )
        #expect(large["max_tokens"] as? Int == 50_000)
        #expect((body["response_format"] as? [String: Any])?["type"] as? String == "json_object")
        let messages = try #require(body["messages"] as? [[String: Any]])
        let system = try #require(messages.first?["content"] as? String)
        #expect(messages.first?["role"] as? String == "system")
        #expect(system.hasPrefix("Tu relis une transcription."))
        #expect(system.contains("json"))
        #expect(system.contains(Self.schema))
        for forbidden in ["temperature", "top_p", "stream", "thinking"] {
            #expect(body[forbidden] == nil, "\(forbidden) ne doit pas être envoyé")
        }
    }

    @Test("DeepSeek : ressources insuffisantes en cours de réponse → réessai")
    func deepSeekRetriesInsufficientResources() async throws {
        let mock = MockLLM([
            .json(200, OpenAIResponses.message(content: "", finish: "insufficient_system_resource")),
            .json(200, OpenAIResponses.success),
        ])
        let response = try await Self.deepSeek(mock).complete(Self.request)
        #expect(response.text.contains("Earfox"))
        #expect(mock.requests.count == 2)
    }

    @Test("DeepSeek : réponse vide (JSON raté) réessayée une fois ; pas chez OpenAI")
    func deepSeekRetriesBlankOnce() async throws {
        let blank = MockReply.json(200, OpenAIResponses.message(content: "   "))
        let once = MockLLM([blank, .json(200, OpenAIResponses.success)])
        let response = try await Self.deepSeek(once).complete(Self.request)
        #expect(response.text.contains("Earfox"))
        #expect(once.requests.count == 2)

        let twice = MockLLM([blank, blank, .json(200, OpenAIResponses.success)])
        await #expect(throws: OpenAICompatibleClient.blankResponse) { try await Self.deepSeek(twice).complete(Self.request) }
        #expect(twice.requests.count == 2)

        let openAI = MockLLM([blank, .json(200, OpenAIResponses.success)])
        await #expect(throws: OpenAICompatibleClient.blankResponse) { try await Self.openAI(openAI).complete(Self.request) }
        #expect(openAI.requests.count == 1)
    }

    // MARK: - Trousseau

    @Test("Trousseau : seule l'absence de clé donne nil ; un accès refusé est une erreur claire")
    func keychainStatuses() throws {
        #expect(try APIKeyStore.keyValue(status: errSecSuccess, data: Data("sk-x".utf8), provider: .openAI) == "sk-x")
        #expect(try APIKeyStore.keyValue(status: errSecItemNotFound, data: nil, provider: .openAI) == nil)
        #expect(throws: APIKeyError.unreadable(.anthropic, errSecUserCanceled)) {
            try APIKeyStore.keyValue(status: errSecUserCanceled, data: nil, provider: .anthropic)
        }
        #expect(throws: APIKeyError.unreadable(.openAI, errSecInteractionNotAllowed)) {
            try APIKeyStore.keyValue(status: errSecInteractionNotAllowed, data: nil, provider: .openAI)
        }
        let denied = APIKeyError.unreadable(.anthropic, errSecAuthFailed).localizedDescription
        #expect(denied.contains("refusé"))
        #expect(!denied.contains("Ajoute ta clé"))
    }

    // MARK: - Catalogue et clés

    @Test("Catalogue : bon client pour chaque fournisseur, identifiants uniques, DeepSeek à jour")
    func catalogMakesClients() throws {
        #expect(Set(LLMCatalog.models.map(\.id)).count == LLMCatalog.models.count)
        #expect(LLMCatalog.model(id: LLMCatalog.defaultModelID) != nil)
        #expect(!LLMCatalog.models.contains { $0.modelID == "deepseek-chat" })

        for model in LLMCatalog.models {
            let client = LLMCatalog.makeClient(for: model, apiKey: "k")
            #expect(client.model == model)
            switch model.provider {
            case .anthropic:
                #expect(client is AnthropicClient)
            case .openAI:
                #expect((client as? OpenAICompatibleClient)?.flavor == .openAI)
            case .deepSeek:
                #expect((client as? OpenAICompatibleClient)?.flavor == .deepSeek)
            case .appleIntelligence:
                #expect(client is AppleFoundationClient)
            case .elevenLabs:
                Issue.record("ElevenLabs n'a pas de LLM")
            }
        }
    }

    @Test("Catalogue : Claude Opus 5.6 et Sonnet 5.6 au choix, à côté des 5.5 ; le défaut ne change pas")
    func claude56Models() throws {
        #expect(LLMCatalog.model(id: "anthropic/claude-opus-5-6")?.displayName == "Claude Opus 5.6")
        #expect(LLMCatalog.model(id: "anthropic/claude-sonnet-5-6")?.displayName == "Claude Sonnet 5.6")
        #expect(LLMCatalog.defaultModelID == "anthropic/claude-opus-5-5")

        // Un choix fait avant leur arrivée reste au catalogue, et prêt avec sa clé.
        let defaults = UserDefaults(suiteName: "earfox-claude56-\(UUID().uuidString)")!
        for id in ["anthropic/claude-opus-5-5", "anthropic/claude-sonnet-5-5"] {
            defaults.set(id, forKey: ReviewSettings.modelKey)
            let selected = ReviewSettings.selectedModel(in: defaults)
            #expect(selected.id == id)
            #expect(LLMCatalog.readiness(of: selected, hasKey: { $0 == .anthropic }) == .ready)
        }
    }

    @Test("Réglages › Clés API : les quatre fournisseurs")
    func supportedProviders() {
        #expect(APIProvider.supported == [.elevenLabs, .openAI, .anthropic, .deepSeek])
        #expect(APIProvider.openAI.usage.contains("relecture"))
    }
}

// MARK: - Clé lue par la relecture

/// La relecture lit la clé hors du thread principal et distingue « pas de clé » de « accès refusé ».
@Suite("Relecture : lecture de la clé")
@MainActor
struct ReviewKeyLoadingTests {
    static let transcript = TestTranscripts.make([("S1", "Bonjour tout le monde")])

    func reviewer(_ library: TestLibrary, hasKey: Bool, apiKey: @escaping (APIProvider) async throws -> String?) -> ReviewCoordinator {
        var services = ReviewServices()
        services.selectedModel = { TestModels.gpt }
        services.hasKey = { _ in hasKey }
        services.apiKey = apiKey
        services.makeClient = { _, _ in FakeLLMClient(responses: [reviewJSON([])]) }
        services.retryDelay = .zero
        return ReviewCoordinator(store: library.store, glossary: library.glossary, services: services)
    }

    @Test("Accès au Trousseau refusé : message du Trousseau, pas « ajoute ta clé »")
    func keychainDenied() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let id = try library.addRecording(transcript: Self.transcript)
        let error = APIKeyError.unreadable(.openAI, errSecUserCanceled)
        let reviewer = reviewer(library, hasKey: true) { _ in throw error }
        reviewer.start(id)
        try await waitUntil { !reviewer.state(for: id).isRunning }
        #expect(reviewer.state(for: id) == .failed(error.localizedDescription))
    }

    @Test("Clé présente mais vide à la lecture : clé manquante")
    func keyVanished() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let id = try library.addRecording(transcript: Self.transcript)
        let reviewer = reviewer(library, hasKey: true) { _ in nil }
        reviewer.start(id)
        try await waitUntil { !reviewer.state(for: id).isRunning }
        #expect(reviewer.state(for: id) == .failed(LLMError.missingAPIKey(.openAI).localizedDescription))
    }
}

// MARK: - En vrai

/// Un appel réel à OpenAI (gpt-5-mini, < 0,01 $). Lancer avec :
/// TEST_RUNNER_EARFOX_OPENAI_LIVE=1 TEST_RUNNER_OPENAI_API_KEY=… xcodebuild test-without-building …
///   -only-testing:EarfoxTests/LLMLiveTests
@Suite("Clients LLM en vrai")
nonisolated struct LLMLiveTests {
    @Test(
        "OpenAI gpt-5-mini : petit schéma JSON, réponse lisible",
        .enabled(if: ProcessInfo.processInfo.environment["EARFOX_OPENAI_LIVE"] == "1"),
        .timeLimit(.minutes(3))
    )
    func openAILive() async throws {
        let key = try #require(ProcessInfo.processInfo.environment["OPENAI_API_KEY"].flatMap { $0.isEmpty ? nil : $0 })
        let model = try #require(LLMCatalog.model(id: "openAI/gpt-5-mini"))
        let client = LLMCatalog.makeClient(for: model, apiKey: key)
        let schema = #"{"type":"object","properties":{"mot":{"type":"string"}},"required":["mot"],"additionalProperties":false}"#
        let request = LLMRequest(
            system: "Tu corriges un mot mal entendu dans une transcription. Réponds en JSON.",
            prompt: "La transcription dit « Erfox », mais on parle de l'application Earfox. Quel est le bon mot ?",
            maxOutputTokens: 2_000,
            jsonSchema: schema,
            schemaName: "correction"
        )
        let start = Date()
        let response = try await client.complete(request)
        print("LLM-LIVE| gpt-5-mini \(String(format: "%.1f", Date().timeIntervalSince(start))) s, in=\(response.inputTokens ?? -1) out=\(response.outputTokens ?? -1) : \(response.text)")

        let object = try #require(try JSONSerialization.jsonObject(with: Data(response.text.utf8)) as? [String: Any])
        let word = try #require(object["mot"] as? String)
        #expect(word.contains("Earfox"))
        #expect((response.inputTokens ?? 0) > 0)
        #expect((response.outputTokens ?? 0) > 0)
    }
}

// MARK: - Réponses types

/// Flux SSE réaliste de l'API Messages : réflexion, puis texte en deux morceaux.
nonisolated enum AnthropicStream {
    static let messageStart = ("message_start", #"{"type": "message_start", "message": {"id": "msg_01", "type": "message", "role": "assistant", "model": "claude-opus-5-5", "content": [], "stop_reason": null, "stop_sequence": null, "usage": {"input_tokens": 120, "cache_creation_input_tokens": 0, "cache_read_input_tokens": 30, "output_tokens": 1}}}"#)

    /// - Parameter texts: les morceaux de texte de la réponse ; par défaut un JSON de relecture en deux morceaux.
    static func success(stopReason: String = "end_turn", texts: [String]? = nil) -> [(String, String)] {
        let deltas = texts?.map(textDelta) ?? [
            ("content_block_delta", #"{"type": "content_block_delta", "index": 2, "delta": {"type": "text_delta", "text": "{\"corrections\": [{\"original\": \"Erfox\", "}}"#),
            ("content_block_delta", #"{"type": "content_block_delta", "index": 2, "delta": {"type": "text_delta", "text": "\"proposition\": \"Earfox — réécouté\"}]}"}}"#),
        ]
        return [
            messageStart,
            ("content_block_start", #"{"type": "content_block_start", "index": 0, "content_block": {"type": "thinking", "thinking": "", "signature": ""}}"#),
            ("content_block_delta", #"{"type": "content_block_delta", "index": 0, "delta": {"type": "thinking_delta", "thinking": "Je réfléchis au mot « Erfox »."}}"#),
            ("content_block_delta", #"{"type": "content_block_delta", "index": 0, "delta": {"type": "signature_delta", "signature": "EqQBCgIYAhIM1gbcDa9GJwZA2b3h"}}"#),
            ("content_block_stop", #"{"type": "content_block_stop", "index": 0}"#),
            ("ping", #"{"type": "ping"}"#),
            ("content_block_start", #"{"type": "content_block_start", "index": 1, "content_block": {"type": "redacted_thinking", "data": "EmwKAhgBEgy3va3pzix"}}"#),
            ("content_block_stop", #"{"type": "content_block_stop", "index": 1}"#),
            ("content_block_start", #"{"type": "content_block_start", "index": 2, "content_block": {"type": "text", "text": ""}}"#),
        ] + deltas + [
            ("content_block_stop", #"{"type": "content_block_stop", "index": 2}"#),
            ("message_delta", #"{"type": "message_delta", "delta": {"stop_reason": "\#(stopReason)", "stop_sequence": null}, "usage": {"output_tokens": 245}}"#),
            ("message_stop", #"{"type": "message_stop"}"#),
        ]
    }

    /// Un morceau de texte. Seuls `\`, `"` et les fins de ligne sont échappés : U+2028, U+2029 et U+0085
    /// restent bruts dans le JSON, ce que la norme JSON permet.
    static func textDelta(_ text: String) -> (String, String) {
        let escaped = text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
        return ("content_block_delta", #"{"type": "content_block_delta", "index": 2, "delta": {"type": "text_delta", "text": "\#(escaped)"}}"#)
    }
}

/// Réponses Chat Completions (OpenAI et DeepSeek).
nonisolated enum OpenAIResponses {
    static let success = message(content: #"{"corrections": [{"original": "Erfox", "proposition": "Earfox"}]}"#)

    static func message(content: String?, refusal: String? = nil, reasoning: String? = nil, finish: String = "stop") -> String {
        var message: [String: Any] = ["role": "assistant", "content": content.map { $0 as Any } ?? NSNull(), "refusal": refusal.map { $0 as Any } ?? NSNull()]
        if let reasoning { message["reasoning_content"] = reasoning }
        let object: [String: Any] = [
            "id": "chatcmpl-1",
            "object": "chat.completion",
            "model": "gpt-5.5",
            "choices": [["index": 0, "message": message, "finish_reason": finish]],
            "usage": [
                "prompt_tokens": 812, "completion_tokens": 1_204, "total_tokens": 2_016,
                "completion_tokens_details": ["reasoning_tokens": 1_100],
            ],
        ]
        let data = try! JSONSerialization.data(withJSONObject: object)
        return String(decoding: data, as: UTF8.self)
    }
}

// MARK: - Faux réseau

/// Réponse du faux serveur : statut, en-têtes, corps envoyé en morceaux ; ou pas de réponse du tout.
nonisolated struct MockReply: Sendable {
    var status: Int
    var headers: [String: String] = [:]
    var chunks: [Data] = []
    /// Ne répond jamais (pour l'annulation).
    var hangs = false
    /// Erreur réseau : tout de suite si `status` vaut 0, sinon après l'en-tête et les morceaux.
    var failsWith: URLError.Code?

    static func failure(_ code: URLError.Code) -> MockReply {
        MockReply(status: 0, failsWith: code)
    }

    static func json(_ status: Int, _ body: String, headers: [String: String] = [:]) -> MockReply {
        MockReply(status: status, headers: headers.merging(["Content-Type": "application/json"]) { mine, _ in mine }, chunks: [Data(body.utf8)])
    }

    /// Flux SSE découpé en morceaux de `chunkSize` octets, au milieu des lignes et des caractères.
    static func sse(_ events: [(String, String)], chunkSize: Int = 64) -> MockReply {
        let text = events.map { "event: \($0.0)\ndata: \($0.1)\n\n" }.joined()
        let data = Data(text.utf8)
        let chunks = stride(from: 0, to: data.count, by: chunkSize).map { data[$0..<min($0 + chunkSize, data.count)] }
        return MockReply(status: 200, headers: ["Content-Type": "text/event-stream"], chunks: chunks.map { Data($0) })
    }

    static let hang = MockReply(status: 0, hangs: true)
}

/// Une session dont les requêtes sont servies par `MockLLMProtocol`, dans l'ordre des réponses données
/// (la dernière se répète). Chaque instance a son jeton, pour que les tests en parallèle ne se mélangent pas.
nonisolated final class MockLLM: Sendable {
    let token = UUID().uuidString
    let session: URLSession

    init(_ replies: [MockReply]) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockLLMProtocol.self]
        configuration.httpAdditionalHeaders = [MockLLMProtocol.tokenHeader: token]
        session = URLSession(configuration: configuration)
        MockLLMProtocol.register(token, replies: replies)
    }

    var requests: [URLRequest] { MockLLMProtocol.state(token)?.requests ?? [] }

    /// Corps JSON de la requête numéro `index`.
    func json(_ index: Int) throws -> [String: Any] {
        let body = try #require(MockLLMProtocol.state(token)?.bodies[safe: index])
        return try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
    }
}

nonisolated final class MockLLMProtocol: URLProtocol, @unchecked Sendable {
    static let tokenHeader = "X-Earfox-Mock-LLM"

    struct State: Sendable {
        var replies: [MockReply]
        var requests: [URLRequest] = []
        var bodies: [Data] = []
    }

    private static let store = LockedBox<[String: State]>([:])

    static func register(_ token: String, replies: [MockReply]) {
        store.withLock { $0[token] = State(replies: replies) }
    }

    static func state(_ token: String) -> State? {
        store.withLock { $0[token] }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.value(forHTTPHeaderField: tokenHeader) != nil
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let token = request.value(forHTTPHeaderField: Self.tokenHeader), let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let body = request.httpBody ?? request.httpBodyStream.map(Self.read) ?? Data()
        let reply: MockReply? = Self.store.withLock { store in
            guard var state = store[token], !state.replies.isEmpty else { return nil }
            let index = min(state.requests.count, state.replies.count - 1)
            state.requests.append(request)
            state.bodies.append(body)
            store[token] = state
            return state.replies[index]
        }
        guard let reply else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        if reply.hangs { return }
        if reply.status == 0, let code = reply.failsWith {
            client?.urlProtocol(self, didFailWithError: URLError(code))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        for chunk in reply.chunks {
            client?.urlProtocol(self, didLoad: chunk)
        }
        if let code = reply.failsWith {
            client?.urlProtocol(self, didFailWithError: URLError(code))
            return
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func read(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

/// Petit verrou pour l'état partagé du faux réseau.
nonisolated final class LockedBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func withLock<T>(_ body: (inout Value) -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body(&value)
    }
}

nonisolated private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
