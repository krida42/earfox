import AVFoundation
@preconcurrency import CoreML
import Foundation
@preconcurrency import FluidAudio
@preconcurrency import WhisperKit

/// Transcription locale : FluidAudio (pyannote + VBx) pour savoir qui parle quand, Whisper (WhisperKit) pour le texte.
///
/// La diarisation passe d'abord : elle dit où l'on parle. Whisper ne lit ensuite que ces passages, regroupés
/// en fenêtres de ~28 s (`PassagePlanner`), avec une seule langue pour tout le fichier. Chaque passage parlé
/// doit finir avec du texte : sinon il est retranscrit seul, autrement, puis marqué « non transcrit ».
/// Si la diarisation ne trouve personne, Whisper lit les passages assez forts pour être de la voix, avec un seul
/// speaker ; l'audio n'est « silencieux » que s'il n'y a ni l'un ni l'autre.
/// Les modèles sont chargés l'un après l'autre et libérés à la fin de leur étape (16 Go de RAM).
actor LocalWhisperEngine: TranscriptionEngine {
    nonisolated let id = EngineRegistry.localWhisperID
    nonisolated let displayName: String

    private let speechModelFolder: URL
    private let tokenizerFolder: URL
    private let diarizationFolder: URL

    init(modelName: String, speechModelFolder: URL, tokenizerFolder: URL, diarizationFolder: URL) {
        self.displayName = modelName
        self.speechModelFolder = speechModelFolder
        self.tokenizerFolder = tokenizerFolder
        self.diarizationFolder = diarizationFolder
    }

    static let maxDuration: TimeInterval = 4 * 3600
    /// Transcriptions Whisper menées en parallèle.
    static let concurrentSlices = 4

    func transcribe(
        audioURL: URL,
        options: TranscriptionOptions,
        progress: @escaping @Sendable (TranscriptionProgress) -> Void
    ) async throws -> Transcript {
        progress(TranscriptionProgress(.preparing))
        // « Pas téléchargé » seulement si le dossier ou le marqueur manque vraiment ; vérifié avant la diarisation
        // pour ne pas la faire pour rien.
        guard FileManager.default.fileExists(atPath: speechModelFolder.appending(path: LocalModelManager.readyMarker).path) else {
            throw TranscriptionError.modelNotInstalled(displayName)
        }
        // Garde-fou mémoire (tout l'audio est décodé en RAM : ~230 Mo par heure).
        let seconds = (try? await AVURLAsset(url: audioURL).load(.duration).seconds) ?? 0
        if seconds.isFinite, seconds > Self.maxDuration {
            throw TranscriptionError.localEngineFailed(String(localized: "fichier trop long pour la transcription locale (plus de 4 h). Utilise Scribe."))
        }
        let samples = try await AudioDecoder.decodeMono16k(url: audioURL)
        try Task.checkCancellation()
        guard samples.count >= Int(AudioDecoder.sampleRate / 2) else {
            throw TranscriptionError.emptyTranscript
        }
        let duration = Double(samples.count) / AudioDecoder.sampleRate

        // 1. Qui parle quand, avec FluidAudio : c'est aussi ce qui dit où il y a de la parole
        // (complété par l'énergie de l'audio, pour les voix faibles ou les réponses très courtes).
        // Sans aucun tour (FluidAudio n'a trouvé aucune voix), l'énergie seule dit où lire, avec un seul speaker.
        let turns = try await diarize(samples: samples, options: options, progress: progress)
        try Task.checkCancellation()
        let plan = PassagePlanner.plan(
            turns: turns,
            duration: duration,
            energy: EnergyEnvelope(samples: samples, sampleRate: AudioDecoder.sampleRate)
        )
        // Ni parole ni passage assez fort : l'audio est silencieux.
        guard !plan.windows.isEmpty else { throw TranscriptionError.emptyTranscript }

        // 2. Texte avec Whisper, sur les passages parlés seulement
        let speech = try await transcribeSpeech(samples: samples, plan: plan, options: options, progress: progress)
        try Task.checkCancellation()

        // 3. Assemblage (un repère « non transcrit » prend le speaker de son passage, comme un mot ;
        // sans aucun tour, tous les mots vont à un seul speaker)
        progress(TranscriptionProgress(.finishing))
        let labeled = TranscriptBuilder.assignSpeakers(words: speech.words, turns: turns)
        return Transcript(
            engineID: id,
            engineName: displayName,
            languageCode: speech.language,
            segments: TranscriptBuilder.makeSegments(from: labeled)
        )
    }

    // MARK: - Whisper

    private func transcribeSpeech(
        samples: [Float],
        plan: PassagePlanner.Plan,
        options: TranscriptionOptions,
        progress: @escaping @Sendable (TranscriptionProgress) -> Void
    ) async throws -> (words: [TranscriptWord], language: String?) {
        progress(TranscriptionProgress(.loadingModels))
        let config = WhisperKitConfig(
            modelFolder: speechModelFolder.path,
            tokenizerFolder: tokenizerFolder,
            verbose: false,
            logLevel: .error,
            prewarm: false,
            load: true,
            download: false
        )
        let whisper: WhisperKit
        do {
            whisper = try await WhisperKit(config)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw TranscriptionError.localEngineFailed(String(localized: "impossible de charger Whisper (\(error.localizedDescription)). Ferme quelques apps pour libérer de la mémoire, ou essaie un modèle plus léger dans Réglages › Modèles."))
        }
        do {
            let result = try await Self.transcribePassages(
                model: WhisperModel(whisper),
                samples: samples,
                plan: plan,
                options: options,
                progress: progress
            )
            await whisper.unloadModels()
            return result
        } catch {
            await whisper.unloadModels()
            throw error
        }
    }

    /// Fenêtres, vérification, nouveaux essais et repères « non transcrit ».
    private nonisolated static func transcribePassages(
        model: WhisperModel,
        samples: [Float],
        plan: PassagePlanner.Plan,
        options: TranscriptionOptions,
        progress: @escaping @Sendable (TranscriptionProgress) -> Void
    ) async throws -> (words: [TranscriptWord], language: String?) {
        let duration = Double(samples.count) / AudioDecoder.sampleRate
        progress(TranscriptionProgress(.transcribing, fraction: 0))

        // Langue : celle choisie, sinon détectée une seule fois (fenêtres où la diarisation entend le plus de
        // parole) puis imposée partout. Détectée fenêtre par fenêtre, Whisper change de langue en cours de route
        // et traduit au lieu de transcrire.
        var language = options.languageCode.flatMap { $0.isEmpty ? nil : $0 }
        if language == nil {
            language = await detectLanguage(model: model, samples: samples, plan: plan)
        }
        try Task.checkCancellation()

        let keyterms = options.keyterms.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        var promptTokens: [Int]?
        if !keyterms.isEmpty, let tokenizer = model.whisper.tokenizer {
            let prompt = " " + keyterms.prefix(60).joined(separator: ", ")
            promptTokens = tokenizer.encode(text: prompt).filter { $0 < tokenizer.specialTokens.specialTokenBegin }
        }

        // 1. Les fenêtres. L'avancement compte les fenêtres finies (95 %), la vérification fait le reste.
        let windowJobs = plan.windows.map {
            SliceJob(slice: PassagePlanner.Span(start: $0.start, end: $0.end), options: decodingOptions(language: language, promptTokens: promptTokens))
        }
        let windowOutcomes = try await transcribeSlices(windowJobs, samples: samples, model: model) { done in
            progress(TranscriptionProgress(.transcribing, fraction: 0.95 * Double(done) / Double(windowJobs.count)))
        }
        // Une fenêtre en échec est traitée comme une fenêtre vide ; si toutes échouent, l'erreur remonte.
        if let error = firstFailureIfAllFailed(windowOutcomes) {
            if let error = error as? TranscriptionError { throw error }
            throw TranscriptionError.localEngineFailed(String(localized: "Whisper n'a pu transcrire aucun passage (\(error.localizedDescription))."))
        }
        var words: [TranscriptWord] = []
        var emptyWindows = Set<Int>()
        var detected: [String] = []
        for (index, outcome) in windowOutcomes.enumerated() {
            guard case .success(let slice) = outcome else {
                emptyWindows.insert(index)
                continue
            }
            let kept = PassagePlanner.removeHallucinations(slice.segments, regions: plan.regions, speech: plan.speech)
            if kept.isEmpty { emptyWindows.insert(index) }
            words += kept
            if let code = slice.language { detected.append(code) }
        }
        // Détection impossible avant : on garde la langue la plus fréquente des fenêtres.
        if language == nil { language = mostCommonLanguage(detected) }

        // 2. Vérification : chaque passage parlé doit avoir du texte. Sinon, il est retranscrit seul, avec
        // chacun des décodages de `retryOptions` tour à tour (seul ce qui reste vide passe à l'essai suivant),
        // puis couvert par un repère « non transcrit ».
        let pending = PassagePlanner.retrySpans(
            regions: plan.speech,
            emptyWindows: emptyWindows.sorted().map { plan.windows[$0] },
            words: words
        )
        let attempts = retryOptions(language: language, promptTokens: promptTokens)
        words = try await PassagePlanner.verify(
            pending: pending,
            words: words,
            attempts: attempts.count,
            plan: plan,
            duration: duration
        ) { attempt, slices in
            let jobs = slices.map { SliceJob(slice: $0, options: attempts[attempt]) }
            let outcomes = try await transcribeSlices(jobs, samples: samples, model: model) { done in
                let step = (Double(attempt) + Double(done) / Double(jobs.count)) / Double(attempts.count)
                progress(TranscriptionProgress(.transcribing, fraction: 0.95 + 0.05 * step))
            }
            return outcomes.map { (try? $0.get())?.segments }
        }
        progress(TranscriptionProgress(.transcribing, fraction: 1))

        // Aucun mot reconnu :
        // - rien que l'énergie (la diarisation n'a trouvé personne) : bruit ou musique, « aucune parole » ;
        // - de la parole : jamais d'échec global (SPEC), les repères « Passage non transcrit » sont gardés,
        //   réécoutables, et l'enregistrement peut être retranscrit avec un autre moteur.
        if !words.contains(where: { !$0.isUntranscribed }), plan.speech.isEmpty || words.isEmpty {
            throw TranscriptionError.emptyTranscript
        }
        return (words, language)
    }

    /// Réglages de décodage des fenêtres : langue imposée (ou détectée par fenêtre si la détection globale
    /// a échoué), mots horodatés, glossaire en invite.
    nonisolated static func decodingOptions(language: String?, promptTokens: [Int]?) -> DecodingOptions {
        var decode = DecodingOptions(
            verbose: false,
            task: .transcribe,
            language: language,
            temperatureFallbackCount: 3,
            usePrefillPrompt: true,
            detectLanguage: language == nil,
            skipSpecialTokens: true,
            wordTimestamps: true
        )
        // Seuil propre à WhisperKit (absent de Whisper d'OpenAI) : le premier jeton est l'horodatage du début
        // de la parole, souvent incertain quand l'extrait ne commence pas pile sur une voix. Il faisait rejeter
        // le décodage normal (température 0) et retomber sur un tirage au hasard, parfois vide.
        // Les seuils de silence, de confiance et de répétition restent actifs.
        decode.firstTokenLogProbThreshold = nil
        decode.promptTokens = promptTokens
        return decode
    }

    /// Décodages essayés, dans l'ordre, sur un passage resté sans texte (retranscrit seul, avec une marge) :
    /// 1. les mêmes réglages : l'extrait plus court suffit souvent ;
    /// 2. sans le glossaire en invite, qui peut faire dérailler le décodage ;
    /// 3. sans invite, en partant d'une température plus haute (tirages variés).
    /// Le seuil de silence reste actif partout : un bruit pris pour de la parole donne un repère
    /// « non transcrit », jamais du texte inventé.
    nonisolated static func retryOptions(language: String?, promptTokens: [Int]?) -> [DecodingOptions] {
        let first = decodingOptions(language: language, promptTokens: promptTokens)
        let second = decodingOptions(language: language, promptTokens: nil)
        var third = second
        third.temperature = 0.2
        third.temperatureFallbackCount = 4
        return promptTokens == nil ? [first, third] : [first, second, third]
    }

    // MARK: - Extraits

    /// WhisperKit n'est pas marqué `Sendable`, mais transcrit lui-même plusieurs extraits en parallèle
    /// (`transcribeWithOptions`) : on fait de même, une instance pour toutes les tâches.
    nonisolated struct WhisperModel: @unchecked Sendable {
        let whisper: WhisperKit
        init(_ whisper: WhisperKit) { self.whisper = whisper }
    }

    /// Un extrait à transcrire : `slice` en secondes dans le fichier.
    nonisolated struct SliceJob: Sendable {
        var slice: PassagePlanner.Span
        var options: DecodingOptions
    }

    /// Résultat d'un extrait : les mots de chaque segment Whisper, à l'heure du fichier.
    nonisolated struct SliceTranscript: Sendable {
        var segments: [[TranscriptWord]]
        var language: String?
    }

    /// Transcrit les extraits, au plus `concurrentSlices` à la fois. Un extrait en échec donne `.failure`
    /// sans arrêter les autres ; l'annulation, elle, arrête tout. `onDone` reçoit le nombre d'extraits finis.
    private nonisolated static func transcribeSlices(
        _ jobs: [SliceJob],
        samples: [Float],
        model: WhisperModel,
        onDone: (Int) -> Void
    ) async throws -> [Result<SliceTranscript, any Error>] {
        var outcomes = [Result<SliceTranscript, any Error>?](repeating: nil, count: jobs.count)
        await withTaskGroup(of: (Int, Result<SliceTranscript, any Error>).self) { group in
            var next = 0
            func addNext() {
                guard next < jobs.count else { return }
                let index = next
                let job = jobs[index]
                next += 1
                group.addTask {
                    do {
                        return (index, .success(try await transcribeSlice(job, samples: samples, model: model)))
                    } catch {
                        return (index, .failure(error))
                    }
                }
            }
            for _ in 0..<min(concurrentSlices, jobs.count) { addNext() }
            var done = 0
            for await (index, outcome) in group {
                outcomes[index] = outcome
                done += 1
                onDone(done)
                if Task.isCancelled { group.cancelAll() } else { addNext() }
            }
        }
        try Task.checkCancellation()
        let results = outcomes.map { $0 ?? .failure(CancellationError()) }
        for case .failure(let error) in results where error is CancellationError {
            throw CancellationError()
        }
        return results
    }

    private nonisolated static func transcribeSlice(
        _ job: SliceJob,
        samples: [Float],
        model: WhisperModel
    ) async throws -> SliceTranscript {
        let rate = AudioDecoder.sampleRate
        let first = min(max(0, Int(job.slice.start * rate)), samples.count)
        let last = min(max(first, Int(job.slice.end * rate)), samples.count)
        guard last > first else { return SliceTranscript(segments: [], language: nil) }
        let results = try await model.whisper.transcribe(audioArray: Array(samples[first..<last]), decodeOptions: job.options)
        let offset = Double(first) / rate
        let range = PassagePlanner.Span(start: offset, end: Double(last) / rate)
        let segments = results
            .flatMap(\.segments)
            .sorted { $0.start < $1.start }
            .map { PassagePlanner.shift(words(of: $0), by: offset, within: range) }
            .filter { !$0.isEmpty }
        return SliceTranscript(segments: segments, language: results.first?.language)
    }

    /// Mots d'un segment Whisper (heure de l'extrait). Sans horodatage au mot, le texte du segment est
    /// réparti sur sa durée plutôt que perdu.
    nonisolated static func words(of segment: TranscriptionSegment) -> [TranscriptWord] {
        if let timings = segment.words, !timings.isEmpty {
            return mergeWordPieces(timings.map {
                WordPiece(raw: $0.word, start: TimeInterval($0.start), end: TimeInterval($0.end), confidence: Double($0.probability))
            })
        }
        let pieces = segment.text.split(whereSeparator: \.isWhitespace).map(String.init)
            .filter { !($0.hasPrefix("<|") && $0.hasSuffix("|>")) }
        guard !pieces.isEmpty else { return [] }
        let start = TimeInterval(segment.start)
        let step = max(TimeInterval(segment.end) - start, 0) / Double(pieces.count)
        return mergeWordPieces(pieces.enumerated().map { index, text in
            let wordStart = start + Double(index) * step
            return WordPiece(raw: " " + text, start: wordStart, end: wordStart + step, confidence: 0)
        })
    }

    private nonisolated static func firstFailureIfAllFailed(_ outcomes: [Result<SliceTranscript, any Error>]) -> (any Error)? {
        var first: (any Error)?
        for outcome in outcomes {
            guard case .failure(let error) = outcome else { return nil }
            first = first ?? error
        }
        return first
    }

    /// Langue détectée sur les fenêtres où la diarisation entend le plus de parole (vote pondéré par cette parole
    /// et la confiance, voir `PassagePlanner.languageWeights`), nil si impossible.
    private nonisolated static func detectLanguage(model: WhisperModel, samples: [Float], plan: PassagePlanner.Plan) async -> String? {
        let rate = AudioDecoder.sampleRate
        let weights = PassagePlanner.languageWeights(plan.windows, speech: plan.speech)
        var votes: [PassagePlanner.LanguageVote] = []
        for index in PassagePlanner.languageProbeWindows(weights) {
            guard !Task.isCancelled else { return nil }
            let window = plan.windows[index]
            let first = min(max(0, Int(window.start * rate)), samples.count)
            let last = min(max(first, Int(window.end * rate)), samples.count)
            guard last > first,
                  let detection = try? await model.whisper.detectLangauge(audioArray: Array(samples[first..<last]))
            else { continue }
            votes.append(PassagePlanner.LanguageVote(
                language: detection.language,
                logProbability: PassagePlanner.logProbability(of: detection.language, in: detection.langProbs),
                weight: weights[index]
            ))
        }
        return PassagePlanner.chooseLanguage(votes)
    }

    /// Morceau de mot tel que renvoyé par Whisper : un espace en tête marque le début d'un nouveau mot.
    nonisolated struct WordPiece: Sendable {
        var raw: String
        var start: TimeInterval
        var end: TimeInterval
        var confidence: Double
    }

    /// Recolle les morceaux que Whisper sépare : élisions (« d » + « 'avoir »), traits d'union
    /// (« non » + « -propres ») et ponctuation isolée. Les morceaux sans espace en tête ne sont recollés
    /// que dans ces cas, pour ne pas fusionner les langues écrites sans espaces (chinois, japonais…).
    nonisolated static func mergeWordPieces(_ pieces: [WordPiece]) -> [TranscriptWord] {
        let joiners: Set<Character> = ["'", "’", "-", "‑"]
        var words: [TranscriptWord] = []
        for piece in pieces {
            let text = piece.raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, !(text.hasPrefix("<|") && text.hasSuffix("|>")) else { continue }
            let start = piece.start
            let end = max(piece.end, piece.start)

            let startsNewWord = piece.raw.first?.isWhitespace ?? true
            if !startsNewWord, var previous = words.last {
                let isPunctuation = text.allSatisfy { $0.isPunctuation }
                let joins = joiners.contains(text.first!) || joiners.contains(previous.text.last!)
                if isPunctuation || joins {
                    previous.text += text
                    previous.end = max(previous.end, end)
                    previous.confidence = min(previous.confidence ?? piece.confidence, piece.confidence)
                    words[words.count - 1] = previous
                    continue
                }
            }
            words.append(TranscriptWord(text: text, start: start, end: end, confidence: piece.confidence))
        }
        return words
    }

    private nonisolated static func mostCommonLanguage(_ languages: [String]) -> String? {
        let counts = languages.filter { !$0.isEmpty }.reduce(into: [:]) { $0[$1, default: 0] += 1 }
        return counts.max { ($0.value, $1.key) < ($1.value, $0.key) }?.key
    }

    // MARK: - Diarisation

    private func diarize(
        samples: [Float],
        options: TranscriptionOptions,
        progress: @escaping @Sendable (TranscriptionProgress) -> Void
    ) async throws -> [TranscriptBuilder.SpeakerTurn] {
        progress(TranscriptionProgress(.identifyingSpeakers, fraction: 0))
        // Jamais de téléchargement implicite en mode local : le modèle doit être installé.
        guard FileManager.default.fileExists(atPath: LocalModelManager.diarizationFolder.appending(path: LocalModelManager.readyMarker).path) else {
            throw TranscriptionError.modelNotInstalled(String(localized: "Séparation des voix"))
        }
        // Chargement direct des fichiers de notre dossier avec CoreML : ni `prepareModels` ni le Hub de
        // FluidAudio, qui effacent les modèles et les retéléchargent en silence quand un chargement échoue.
        let models: OfflineDiarizerModels
        do {
            models = try Self.loadDiarizerModels(from: LocalModelManager.diarizationFolder)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw TranscriptionError.localEngineFailed(String(localized: "impossible de charger la séparation des voix (\(error.localizedDescription))."))
        }
        try Task.checkCancellation()
        return try await SpeakerCounting.turns(
            samples: samples,
            models: models,
            expectedSpeakers: options.expectedSpeakers
        ) { fraction in
            progress(TranscriptionProgress(.identifyingSpeakers, fraction: fraction))
        }
    }

    /// Construit les modèles de diarisation à partir des fichiers installés, sans aucun accès réseau.
    private static func loadDiarizerModels(from folder: URL) throws -> OfflineDiarizerModels {
        let start = Date()
        let names = ModelNames.OfflineDiarizer.self
        func model(_ file: String, units: MLComputeUnits) throws -> MLModel {
            let configuration = MLModelConfiguration()
            configuration.computeUnits = units
            return try MLModel(contentsOf: folder.appending(path: file), configuration: configuration)
        }
        let segmentation = try model(names.segmentationPath, units: .all)
        // FluidAudio garde FBank sur le CPU (plus rapide pour ce modèle).
        let fbank = try model(names.fbankPath, units: .cpuOnly)
        let embedding = try model(names.embeddingPath, units: .all)
        let plda = try model(names.pldaRhoPath, units: .all)
        let psi = try loadPLDAPsi(folder.appending(path: names.pldaParameters))
        return OfflineDiarizerModels(
            segmentationModel: segmentation,
            fbankModel: fbank,
            embeddingModel: embedding,
            pldaRhoModel: plda,
            pldaPsi: psi,
            compilationDuration: Date().timeIntervalSince(start)
        )
    }

    /// Même lecture que FluidAudio (`tensors.psi.data_base64`, des Float32), reprise ici car privée chez eux.
    private static func loadPLDAPsi(_ url: URL) throws -> [Double] {
        let data = try Data(contentsOf: url)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tensors = root["tensors"] as? [String: Any],
              let psi = tensors["psi"] as? [String: Any],
              let base64 = psi["data_base64"] as? String,
              let decoded = Data(base64Encoded: base64, options: [.ignoreUnknownCharacters]),
              decoded.count >= MemoryLayout<Float>.size
        else {
            throw TranscriptionError.localEngineFailed(String(localized: "paramètres de la séparation des voix illisibles."))
        }
        var floats = [Float](repeating: 0, count: decoded.count / MemoryLayout<Float>.size)
        _ = floats.withUnsafeMutableBytes { decoded.copyBytes(to: $0) }
        return floats.map(Double.init)
    }
}
