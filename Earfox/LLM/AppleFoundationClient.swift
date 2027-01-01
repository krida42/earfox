import Foundation
import FoundationModels

/// Le modèle d'Apple Intelligence, sur le Mac (framework FoundationModels) : gratuit, privé, sans clé ni réseau.
///
/// Ce que disent le SDK (macOS 27) et nos mesures sur un M1 Pro (modèle « AFM 3 Core », décembre 2026) :
/// - fenêtre de contexte : `SystemLanguageModel.contextSize` = 4 096 jetons pour la consigne, la demande et la
///   réponse ensemble (valeur fixe avant macOS 27, lue sur le modèle depuis). D'où des blocs de 500 mots au plus
///   (`LLMCatalog.appleWordsPerRequest`) et la consigne courte de la relecture ;
/// - une session garde l'historique : une session neuve par demande, la consigne système en `instructions` ;
/// - réponse en texte. Un schéma JSON texte ne se traduit pas simplement en génération guidée : il est recopié
///   dans la consigne, et la réponse passe par les lecteurs tolérants de la relecture ;
/// - garde-fous `permissiveContentTransformations` : Earfox ne fait que transformer le texte de l'utilisateur
///   (relecture, ponctuation), le cas prévu par Apple pour ce réglage, qui ne vaut que pour une réponse en texte ;
/// - `respond` lève `CancellationError` dès que la tâche est annulée (vérifié) ;
/// - erreurs : `LanguageModelError` depuis macOS 27, `LanguageModelSession.GenerationError` avant ; traduites en
///   `LLMError` par `llmError(from:)`.
nonisolated struct AppleFoundationClient: LLMClient {
    let model: LLMModel

    func complete(_ request: LLMRequest) async throws -> LLMResponse {
        try await run(request)
    }

    @concurrent
    private func run(_ request: LLMRequest) async throws -> LLMResponse {
        try Task.checkCancellation()
        if let error = Self.readiness().error { throw error }
        let languageModel = SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations)
        let session = LanguageModelSession(model: languageModel, instructions: Self.instructions(for: request))
        let options = GenerationOptions(
            samplingMode: .greedy,
            maximumResponseTokens: Self.maximumResponseTokens(request.maxOutputTokens, contextSize: languageModel.contextSize)
        )
        do {
            let response = try await session.respond(to: request.prompt, options: options)
            try Task.checkCancellation()
            if #available(macOS 27, *) {
                return LLMResponse(
                    text: response.content,
                    inputTokens: response.usage.input.totalTokenCount,
                    outputTokens: response.usage.output.totalTokenCount
                )
            }
            return LLMResponse(text: response.content)
        } catch {
            throw Self.llmError(from: error)
        }
    }

    // MARK: - Demande

    /// La consigne système, suivie du schéma JSON (sans espaces, pour économiser la fenêtre) s'il y en a un.
    static func instructions(for request: LLMRequest) -> String {
        guard let schema = request.jsonSchema?.trimmingCharacters(in: .whitespacesAndNewlines), !schema.isEmpty else {
            return request.system
        }
        let rule = "Answer with a single JSON object that follows this JSON Schema, and nothing else (no code block):\n"
            + minifiedJSON(schema)
        return request.system.isEmpty ? rule : request.system + "\n\n" + rule
    }

    /// Le texte JSON sans les espaces hors des chaînes ; l'ordre des clés est gardé.
    static func minifiedJSON(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        var inString = false
        var escaped = false
        for character in text {
            if inString {
                result.append(character)
                if escaped {
                    escaped = false
                } else if character == "\\" {
                    escaped = true
                } else if character == "\"" {
                    inString = false
                }
            } else if character == "\"" {
                inString = true
                result.append(character)
            } else if !character.isWhitespace {
                result.append(character)
            }
        }
        return result
    }

    /// Plafond de la réponse : rien quand celui demandé ne tient pas dans la fenêtre (les 16 000 jetons des
    /// moteurs). La réponse s'arrête alors au bord de la fenêtre avec une erreur, traduite en `.truncated`, qui
    /// fait redécouper le bloc ; un plafond la couperait sans prévenir.
    static func maximumResponseTokens(_ requested: Int, contextSize: Int) -> Int? {
        requested > 0 && requested < contextSize ? requested : nil
    }

    // MARK: - Disponibilité

    /// Prêt si `SystemLanguageModel.default.availability == .available`, sinon la raison.
    static func readiness() -> LLMReadiness {
        readiness(from: SystemLanguageModel.default.availability)
    }

    static func readiness(from availability: SystemLanguageModel.Availability) -> LLMReadiness {
        switch availability {
        case .available: .ready
        case .unavailable(.appleIntelligenceNotEnabled): .appleIntelligenceDisabled
        case .unavailable(.deviceNotEligible): .deviceNotEligible
        case .unavailable(.modelNotReady): .modelNotReady
        case .unavailable: .unavailable
        }
    }

    // MARK: - Erreurs

    /// Traduit une erreur du framework en `LLMError` ; l'annulation et les `LLMError` passent telles quelles.
    /// - fenêtre de contexte dépassée → `.truncated` (le bloc est redécoupé) ;
    /// - garde-fous ou refus → `.refused` (ce bloc seulement) ;
    /// - modèle pas prêt, langue non prise en charge → `.modelUnavailable` (la relecture s'arrête) ;
    /// - trop de demandes → `.rateLimited` ; délai dépassé, demandes simultanées → `.unavailable` (réessayés).
    static func llmError(from error: any Error) -> any Error {
        if error is CancellationError || error is LLMError { return error }
        if #available(macOS 27, *) {
            if let error = error as? LanguageModelError { return llmError(from: error) }
            if let error = error as? LanguageModelSession.Error {
                switch error {
                case .concurrentRequests, .transcriptMutationWhileResponding: return LLMError.unavailable(.appleIntelligence)
                @unknown default: return unexpected(error)
                }
            }
            if error is SystemLanguageModel.Error { return LLMReadiness.modelNotReady.error! }
        }
        if let error = error as? LanguageModelSession.GenerationError { return llmError(from: error) }
        return unexpected(error)
    }

    @available(macOS 27, *)
    private static func llmError(from error: LanguageModelError) -> LLMError {
        switch error {
        case .contextSizeExceeded:
            return .truncated
        case .guardrailViolation, .refusal:
            return .refused
        case .rateLimited(let detail):
            return .rateLimited(retryAfter: detail.resetDate.map { max(0, $0.timeIntervalSinceNow) })
        case .unsupportedLanguageOrLocale:
            return unsupportedLanguage
        case .timeout:
            return .unavailable(.appleIntelligence)
        case .unsupportedCapability, .unsupportedTranscriptContent, .unsupportedGenerationGuide:
            return unexpected(error)
        @unknown default:
            return unexpected(error)
        }
    }

    /// Erreurs de macOS 26 (remplacées par `LanguageModelError` dans macOS 27).
    private static func llmError(from error: LanguageModelSession.GenerationError) -> LLMError {
        switch error {
        case .exceededContextWindowSize:
            return .truncated
        case .guardrailViolation, .refusal:
            return .refused
        case .assetsUnavailable:
            return LLMReadiness.modelNotReady.error!
        case .unsupportedLanguageOrLocale:
            return unsupportedLanguage
        case .rateLimited:
            return .rateLimited(retryAfter: nil)
        case .concurrentRequests:
            return .unavailable(.appleIntelligence)
        case .decodingFailure:
            return .invalidResponse(error.localizedDescription)
        case .unsupportedGuide:
            return unexpected(error)
        @unknown default:
            return unexpected(error)
        }
    }

    private static var unsupportedLanguage: LLMError {
        .modelUnavailable(String(localized: "Apple Intelligence ne prend pas en charge la langue de cet enregistrement. Choisis un modèle en ligne."))
    }

    private static func unexpected(_ error: any Error) -> LLMError {
        .modelUnavailable(String(localized: "Apple Intelligence n'a pas pu répondre : \(error.localizedDescription)"))
    }
}
