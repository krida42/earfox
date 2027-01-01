import Foundation
import Observation

/// Ce que l'interface affiche pour choisir un moteur.
struct EngineDescriptor: Identifiable, Hashable {
    var id: String
    /// "ElevenLabs Scribe v3", "Whisper (sur ton Mac)"…
    var name: String
    /// Une ligne : "En ligne · très précis · reconnaît les rires", "Local · privé · gratuit"…
    var subtitle: String
    var isLocal: Bool
    /// nil si utilisable ; sinon la raison (clé manquante, modèle à télécharger…).
    var unavailableReason: String?

    var isAvailable: Bool { unavailableReason == nil }
}

/// Liste des moteurs de transcription et fabrique les instances.
@Observable
final class EngineRegistry {
    nonisolated static let scribeID = "elevenlabs.scribe"
    nonisolated static let openAIID = "openai.transcribe"
    nonisolated static let localWhisperID = "local.whisperkit"

    let models: LocalModelManager

    /// Moteur choisi par défaut (persisté).
    var defaultEngineID: String {
        didSet { UserDefaults.standard.set(defaultEngineID, forKey: "transcription.defaultEngineID") }
    }

    /// Incrémenté quand une clé API change, pour rafraîchir les descripteurs.
    var keysRevision = 0 {
        didSet {
            hasElevenLabsKey = APIKeyStore.hasKey(for: .elevenLabs)
            hasOpenAIKey = APIKeyStore.hasKey(for: .openAI)
        }
    }

    /// Présence des clés, lues une fois puis à chaque changement de `keysRevision` (pas à chaque rendu).
    private var hasElevenLabsKey = APIKeyStore.hasKey(for: .elevenLabs)
    private var hasOpenAIKey = APIKeyStore.hasKey(for: .openAI)

    /// Lit la valeur d'une clé : nil si aucune n'est enregistrée, `APIKeyError` si le Trousseau refuse l'accès.
    /// Par défaut `APIKeyStore.loadKey`, qui lit hors du fil principal (macOS peut afficher sa demande
    /// d'autorisation pendant ce temps). Remplacée dans les tests.
    typealias KeyLoader = @Sendable (APIProvider) async throws -> String?
    @ObservationIgnored private let loadKey: KeyLoader

    init(models: LocalModelManager, loadKey: KeyLoader? = nil) {
        self.models = models
        self.loadKey = loadKey ?? { try await APIKeyStore.loadKey(for: $0) }
        defaultEngineID = UserDefaults.standard.string(forKey: "transcription.defaultEngineID") ?? Self.scribeID
    }

    /// Moteurs proposés, dans l'ordre d'affichage.
    var descriptors: [EngineDescriptor] {
        return [scribeDescriptor, openAIDescriptor, localDescriptor]
    }

    private var scribeDescriptor: EngineDescriptor {
        EngineDescriptor(
            id: Self.scribeID,
            name: "ElevenLabs Scribe v3",
            subtitle: String(localized: "En ligne · très précis · repère les rires"),
            isLocal: false,
            unavailableReason: hasElevenLabsKey
                ? nil
                : String(localized: "Ajoute ta clé ElevenLabs dans Réglages › Clés API.")
        )
    }

    private var openAIDescriptor: EngineDescriptor {
        EngineDescriptor(
            id: Self.openAIID,
            name: "OpenAI",
            subtitle: String(localized: "En ligne · gpt-4o-transcribe-diarize · 23 min max"),
            isLocal: false,
            unavailableReason: hasOpenAIKey
                ? nil
                : String(localized: "Ajoute ta clé OpenAI dans Réglages › Clés API.")
        )
    }

    private var localDescriptor: EngineDescriptor {
        let speech = models.activeSpeechModel
        let hasDiarization = models.installedDiarizationModel != nil
        // Un modèle déjà téléchargé dont la préparation a été interrompue : il reste juste à la terminer.
        let pendingSpeech = speech == nil
            ? models.catalog.first { $0.kind == .speechToText && models.isDownloaded($0.id) }
            : nil
        let reason: String? = switch (speech != nil, hasDiarization) {
        case (true, true): nil
        case (false, _) where pendingSpeech != nil:
            String(localized: "Termine l'installation de \(pendingSpeech?.name ?? "Whisper") dans Réglages › Modèles.")
        case (false, true): String(localized: "Télécharge un modèle Whisper dans Réglages › Modèles.")
        case (true, false): String(localized: "Télécharge « Séparation des voix » dans Réglages › Modèles.")
        case (false, false): String(localized: "Télécharge un modèle Whisper et « Séparation des voix » dans Réglages › Modèles.")
        }
        let subtitle = speech.map { String(localized: "Local · privé · gratuit · \($0.name)") }
            ?? String(localized: "Local · privé · gratuit")
        return EngineDescriptor(
            id: Self.localWhisperID,
            name: String(localized: "Whisper sur ton Mac"),
            subtitle: subtitle,
            isLocal: true,
            unavailableReason: reason
        )
    }

    func descriptor(_ id: String) -> EngineDescriptor? { descriptors.first { $0.id == id } }

    /// Moteur présélectionné au moment de transcrire (la touche Retour le lance), ou nil.
    /// Voir `preferredEngine(defaultID:among:)`.
    var preferredEngineID: String? {
        Self.preferredEngine(defaultID: defaultEngineID, among: descriptors)
    }

    /// Règle de présélection, pensée pour qu'un enregistrement ne parte jamais en ligne par surprise :
    /// 1. le moteur par défaut, s'il est utilisable : celui choisi dans Réglages › Transcription, ou Scribe,
    ///    défaut de l'app affiché comme tel dans les Réglages (sa clé ne sert qu'à transcrire) ;
    /// 2. sinon Whisper sur le Mac, s'il est installé ;
    /// 3. sinon rien : la carte attend un clic. Un moteur en ligne qui n'est pas le défaut n'est jamais
    ///    présélectionné, même s'il est le seul utilisable. La clé OpenAI peut n'être là que pour la
    ///    relecture, et un défaut local momentanément indisponible (modèle en préparation, supprimé)
    ///    ne doit pas faire partir l'audio en ligne d'une simple touche Retour. Pour l'avoir présélectionné,
    ///    il suffit d'en faire le moteur par défaut.
    static func preferredEngine(defaultID: String, among descriptors: [EngineDescriptor]) -> String? {
        if let chosen = descriptors.first(where: { $0.id == defaultID }), chosen.isAvailable {
            return chosen.id
        }
        return descriptors.first { $0.isLocal && $0.isAvailable }?.id
    }

    /// Crée une instance prête à transcrire. À appeler depuis la tâche de la transcription : la clé d'un moteur en
    /// ligne y est lue hors du fil principal. Un refus du Trousseau remonte tel quel (`APIKeyError` : « accès
    /// refusé », « Trousseau verrouillé ») ; seule une clé vraiment absente donne « ajoute ta clé ».
    func makeEngine(_ id: String) async throws -> any TranscriptionEngine {
        switch id {
        case Self.scribeID:
            return ElevenLabsScribeEngine(apiKey: try await requireKey(.elevenLabs))

        case Self.openAIID:
            return OpenAITranscribeEngine(apiKey: try await requireKey(.openAI))

        case Self.localWhisperID:
            guard let speech = models.activeSpeechModel,
                  let speechFolder = models.installedFolder(for: speech.id)
            else {
                throw TranscriptionError.modelNotInstalled("Whisper")
            }
            guard models.installedDiarizationModel != nil else {
                throw TranscriptionError.modelNotInstalled(String(localized: "Séparation des voix"))
            }
            return LocalWhisperEngine(
                modelName: String(localized: "\(speech.name) (sur ton Mac)"),
                speechModelFolder: speechFolder,
                tokenizerFolder: models.paths.whisperBase,
                diarizationFolder: models.paths.diarizationBase
            )

        default:
            throw TranscriptionError.unknownEngine(id)
        }
    }

    /// La clé du fournisseur, lue par `loadKey` ; `missingAPIKey` si elle est absente ou vide.
    private func requireKey(_ provider: APIProvider) async throws -> String {
        guard let key = try await loadKey(provider)?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else {
            throw TranscriptionError.missingAPIKey(provider)
        }
        return key
    }
}
