@preconcurrency import FluidAudio
import Foundation
import os

/// Diarisation locale (FluidAudio) et choix du nombre de voix.
/// Point d'entrée unique utilisé par `LocalWhisperEngine` : la façon d'estimer le nombre de voix
/// en mode Auto vit ici.
///
/// Mode Auto, en deux temps :
/// 1. Le regroupement par défaut de FluidAudio (VBx, réglé par pyannote sur de vraies réunions). Il est fiable
///    quand il sépare des voix, mais en fusionne souvent qui se ressemblent (3 voix sur 3 vues comme une seule,
///    un appel à 2 vu comme un monologue).
/// 2. « Une voix de plus ? » : on regroupe en K + 1 voix (K-Means, comme quand l'utilisateur impose le nombre)
///    et on garde ce découpage seulement si toutes les voix sont nettement différentes (`VoiceCheck`).
///    On recommence tant que c'est le cas, jusqu'à `maxAutoSpeakers`. On ne descend jamais sous le résultat de VBx.
///
/// La segmentation et les empreintes vocales (l'essentiel du calcul) ne sont faites qu'une fois : chaque essai
/// ne refait que le regroupement. Pour 1 h d'audio en Release : ~20 s de préparation, puis ~3 s par essai
/// (en général un seul essai refusé) ; quelques millisecondes pour 1 min.
nonisolated enum SpeakerCounting {
    /// Plafond du mode Auto, comme le sélecteur de la carte « Transcrire ».
    static let maxAutoSpeakers = 10

    private static let logger = Logger(subsystem: "app.earfox.Earfox", category: "SpeakerCounting")

    /// Tours de parole de `samples` (mono 16 kHz), hors du fil de l'appelant : le regroupement de FluidAudio
    /// est un long calcul synchrone qui ne doit bloquer ni l'acteur appelant ni le fil principal.
    /// - `expectedSpeakers` : nombre imposé par l'utilisateur, ou nil pour l'estimation automatique.
    /// - `progress` : fraction 0…1, ou nil pour un avancement indéterminé.
    /// - Renvoie [] quand FluidAudio ne trouve aucune voix (silence, un « oui » d'une seconde) : c'est à
    ///   l'appelant de décider quoi faire de l'audio (voir `PassagePlanner.plan`).
    @concurrent
    static func turns(
        samples: [Float],
        models: OfflineDiarizerModels,
        expectedSpeakers: Int?,
        progress: @escaping @Sendable (Double?) -> Void
    ) async throws -> [TranscriptBuilder.SpeakerTurn] {
        // Seule la segmentation donne un avancement : elle occupe 0–50 %, la suite (empreintes vocales,
        // regroupement) est affichée en indéterminé.
        let segmentationProgress: @Sendable (Int, Int) -> Void = { done, total in
            guard total > 0 else { return }
            if done >= total {
                progress(nil)
            } else {
                progress(0.5 * Double(done) / Double(total))
            }
        }
        let duration = Double(samples.count) / AudioDecoder.sampleRate

        do {
            if let expected = expectedSpeakers, expected > 0 {
                // Nombre imposé : FluidAudio regroupe directement en `expected` voix.
                var config = OfflineDiarizerConfig()
                config.clustering.numSpeakers = expected
                let manager = OfflineDiarizerManager(config: config)
                manager.initialize(models: models)
                let result = try await manager.process(audio: samples, progressCallback: segmentationProgress)
                return speakerTurns(of: result)
            }

            // Segmentation et empreintes vocales, une seule fois ; chaque essai ne refait que le regroupement.
            let manager = OfflineDiarizerManager(config: OfflineDiarizerConfig())
            manager.initialize(models: models)
            let prepared = try await manager.prepare(audio: samples, progressCallback: segmentationProgress)
            try Task.checkCancellation()
            return try autoTurns(audioDuration: duration) { speakers in
                var config = OfflineDiarizerConfig()
                if let speakers {
                    config.clustering.numSpeakers = speakers
                    config.exposeChunkEmbeddings = true
                }
                let candidate = OfflineDiarizerManager(config: config)
                candidate.initialize(models: models)
                return try candidate.cluster(prepared)
            }
        } catch OfflineDiarizationError.noSpeechDetected {
            logger.info("Séparation des voix : aucune parole trouvée")
            return []
        }
    }

    /// Choix du nombre de voix en mode Auto, sans les modèles (testé dans `SpeakerCountingTests`).
    /// - `cluster(nil)` : regroupement par défaut de FluidAudio (VBx) ; `cluster(k)` : regroupement en k voix,
    ///   avec les empreintes de chaque fenêtre (`exposeChunkEmbeddings`).
    /// - Sans aucune empreinte vocale, FluidAudio lève `noSpeechDetected` : aucun tour, sans erreur.
    /// - Un essai en k voix qui échoue arrête la recherche : le résultat déjà retenu reste valable.
    static func autoTurns(
        audioDuration: TimeInterval,
        cluster: (Int?) throws -> DiarizationResult
    ) throws -> [TranscriptBuilder.SpeakerTurn] {
        let initial: DiarizationResult
        do {
            initial = try cluster(nil)
        } catch OfflineDiarizationError.noSpeechDetected {
            logger.info("Séparation des voix : aucune parole trouvée")
            return []
        }
        var best = initial
        let initialCount = voices(of: initial).count
        var count = initialCount

        // Une voix de plus, tant que toutes les voix restent nettement différentes.
        while count < maxAutoSpeakers {
            try Task.checkCancellation()
            var target = count + 1
            do {
                var candidate = try cluster(target)
                if voices(of: candidate).count <= count, count + 2 <= maxAutoSpeakers {
                    // FluidAudio n'a pas vraiment refait le regroupement (aucune voix de plus, ce qui arrive avec
                    // K-Means sur peu d'empreintes) : un essai en K + 2 avant de s'arrêter.
                    logger.info("Regroupement en \(target) voix sans voix de plus : essai en \(count + 2)")
                    target = count + 2
                    candidate = try cluster(target)
                }
                let accepted = VoiceCheck.accepts(
                    voiceSamples(of: candidate),
                    voicesInTurns: voices(of: candidate),
                    expected: target,
                    audioDuration: audioDuration
                )
                guard accepted else { break }
                best = candidate
                count = target
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logger.error("Regroupement en \(target) voix impossible : \(error.localizedDescription)")
                break
            }
        }
        logger.info("Nombre de voix (auto) : \(initialCount) selon VBx, \(count) retenues")
        return speakerTurns(of: best)
    }

    private static func speakerTurns(of result: DiarizationResult) -> [TranscriptBuilder.SpeakerTurn] {
        result.segments.map {
            TranscriptBuilder.SpeakerTurn(
                speaker: $0.speakerId,
                start: TimeInterval($0.startTimeSeconds),
                end: TimeInterval($0.endTimeSeconds)
            )
        }
    }

    /// Voix présentes dans les tours de parole (une voix sans aucun tour n'existe pas pour l'utilisateur).
    private static func voices(of result: DiarizationResult) -> Set<String> {
        Set(result.segments.map(\.speakerId))
    }

    private static func voiceSamples(of result: DiarizationResult) -> [VoiceSample] {
        (result.chunkEmbeddings ?? []).map {
            VoiceSample(voice: $0.speakerId, window: $0.chunkIndex, embedding: $0.embedding256)
        }
    }
}

// MARK: - Voix bien distinctes ?

extension SpeakerCounting {
    /// Empreinte vocale d'une voix dans une fenêtre d'analyse (10 s de FluidAudio, une toutes les 2 s).
    nonisolated struct VoiceSample: Sendable {
        var voice: String
        var window: Int
        var embedding: [Float]
    }

    /// Règle qui décide si un découpage en K voix donne bien K personnes, et pas une voix coupée en deux.
    ///
    /// Deux voix sont des personnes différentes si leurs empreintes moyennes (centroïdes) sont :
    /// - à au moins `clearlyApart` (distance cosinus), ou
    /// - entre `minimumApart` et `clearlyApart`, et entendues ensemble comme deux personnes différentes
    ///   (`heardTogether`) : le modèle de segmentation sépare très bien deux voix qui se suivent de près, alors
    ///   qu'une même voix coupée en deux ne se retrouve presque jamais dans une même fenêtre.
    ///   Une fenêtre de 10 s avance de 2 s : un seul échange A → B occupe déjà 2 ou 3 fenêtres de suite. On compte
    ///   donc des **moments** (fenêtres communes consécutives regroupées, `sharedEvents`) : il en faut au moins
    ///   `minimumSharedEvents`, ou bien un seul moment qui couvre au moins `minimumSharedFraction` des fenêtres
    ///   de la voix la plus rare (et au moins `minimumSharedWindows`). Une voix brève (une réplique dans une
    ///   réunion) passe sur un seul échange ; deux grosses voix qui ne se croisent qu'une fois sur tout un long
    ///   fichier (une même personne coupée en deux par un rire) ne passent pas.
    ///
    /// Chaque voix doit aussi peser assez (`minimumSamples` empreintes, `minimumSamplesLongFile` au-delà de
    /// `longFileDuration`, et `minimumShare` du total), pour qu'un bruit, un rire, une toux ou quelques secondes
    /// de musique ne deviennent pas une personne. Le minimum des fichiers courts reste bas : la seconde voix
    /// d'un vrai échange de 18 s n'a que 2 empreintes.
    ///
    /// Seuils réglés sur les enregistrements de test (voir `SpeakerCountingTests`) et sur des mélanges des mêmes
    /// voix : une même voix coupée en deux donne 0,08–0,20, sans fenêtre commune ; des voix différentes donnent
    /// 0,21–0,85, et celles sous 0,30 se croisent en général une seule fois (2 ou 3 fenêtres, 10 à 20 % des
    /// fenêtres de la plus rare). Le piège le plus proche (la réunion à 3 coupée en 4) est à 0,26 sans fenêtre
    /// commune.
    nonisolated enum VoiceCheck {
        static let clearlyApart = 0.30
        static let minimumApart = 0.20
        static let minimumSharedEvents = 2
        static let minimumSharedWindows = 2
        static let minimumSharedFraction = 0.1
        static let minimumSamples = 2
        static let minimumSamplesLongFile = 5
        static let longFileDuration: TimeInterval = 300
        static let minimumShare = 0.01

        /// Vrai si les tours de parole contiennent exactement `expected` voix, toutes nettement différentes.
        /// `audioDuration` : durée du fichier en secondes (0 si inconnue : règles d'un fichier court).
        static func accepts(
            _ samples: [VoiceSample],
            voicesInTurns: Set<String>,
            expected: Int,
            audioDuration: TimeInterval = 0
        ) -> Bool {
            guard expected >= 1, voicesInTurns.count == expected else { return false }
            let usable = samples.filter { voicesInTurns.contains($0.voice) && $0.embedding.allSatisfy(\.isFinite) }
            let byVoice = Dictionary(grouping: usable, by: \.voice)
            guard byVoice.count == expected else { return false }

            let absolute = audioDuration > longFileDuration ? minimumSamplesLongFile : minimumSamples
            let minimumCount = max(absolute, Int((Double(usable.count) * minimumShare).rounded(.up)))
            guard byVoice.values.allSatisfy({ $0.count >= minimumCount }) else { return false }

            let voices = byVoice.keys.sorted()
            let centroids = voices.map { centroid(of: byVoice[$0]!.map(\.embedding)) }
            // Une empreinte moyenne nulle (empreintes opposées, ou toutes nulles) ne dit rien de la voix :
            // sa distance aux autres n'a pas de sens, la voix n'est pas « nettement différente ».
            guard centroids.allSatisfy(isUnit) else { return false }
            let windows = voices.map { Set(byVoice[$0]!.map(\.window)) }
            for a in voices.indices {
                for b in voices.indices where b > a {
                    let distance = cosineDistance(centroids[a], centroids[b])
                    if distance >= clearlyApart { continue }
                    if distance < minimumApart { return false }
                    if !heardTogether(windows[a], windows[b]) { return false }
                }
            }
            return true
        }

        /// Deux voix proches entendues comme deux personnes (fenêtres `a` et `b`) : à plusieurs moments, ou sur une
        /// part suffisante de la voix la plus rare (voir `VoiceCheck`).
        static func heardTogether(_ a: Set<Int>, _ b: Set<Int>) -> Bool {
            if sharedEvents(a, b) >= minimumSharedEvents { return true }
            let shared = a.intersection(b).count
            let rarer = min(a.count, b.count)
            let needed = max(minimumSharedWindows, Int((minimumSharedFraction * Double(rarer) - 1e-9).rounded(.up)))
            return shared >= needed
        }

        /// Moments où deux voix sont présentes dans les mêmes fenêtres : fenêtres communes consécutives regroupées.
        static func sharedEvents(_ a: Set<Int>, _ b: Set<Int>) -> Int {
            var events = 0
            var previous: Int?
            for window in a.intersection(b).sorted() {
                if previous.map({ window != $0 + 1 }) ?? true { events += 1 }
                previous = window
            }
            return events
        }

        /// Moyenne des empreintes normalisées, elle-même normalisée (vecteur nul si la moyenne est nulle).
        static func centroid(of embeddings: [[Float]]) -> [Double] {
            guard let dimension = embeddings.first?.count else { return [] }
            var sum = [Double](repeating: 0, count: dimension)
            for embedding in embeddings where embedding.count == dimension {
                let unit = normalized(embedding.map(Double.init))
                for index in 0..<dimension { sum[index] += unit[index] }
            }
            return normalized(sum)
        }

        /// 1 − cosinus : 0 pour deux directions identiques, 1 pour deux directions orthogonales.
        static func cosineDistance(_ lhs: [Double], _ rhs: [Double]) -> Double {
            guard lhs.count == rhs.count, !lhs.isEmpty else { return 0 }
            var dot = 0.0
            for index in lhs.indices { dot += lhs[index] * rhs[index] }
            return 1 - dot
        }

        /// Vrai pour un vecteur de norme 1 (à l'arrondi près) : un centroïde utilisable.
        private static func isUnit(_ vector: [Double]) -> Bool {
            let norm = vector.reduce(0) { $0 + $1 * $1 }.squareRoot()
            return norm.isFinite && abs(norm - 1) < 1e-6
        }

        private static func normalized(_ vector: [Double]) -> [Double] {
            let norm = vector.reduce(0) { $0 + $1 * $1 }.squareRoot()
            return norm > 0 && norm.isFinite ? vector.map { $0 / norm } : [Double](repeating: 0, count: vector.count)
        }
    }
}
