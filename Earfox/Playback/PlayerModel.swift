import AVFoundation
import Foundation
import Observation

/// Lecture de l'audio d'un enregistrement, synchronisée avec la transcription.
///
/// `currentTime` change ~30 fois par seconde : seule la barre de lecture le lit.
/// La transcription ne lit que `activeSegmentID` / `activeWordIndex`, qui ne changent
/// qu'au changement de segment ou de mot.
@Observable
final class PlayerModel {
    private(set) var currentTime: TimeInterval = 0
    private(set) var duration: TimeInterval = 0
    private(set) var isPlaying = false
    private(set) var rate: Float = 1
    /// Amplitudes normalisées (0…1) pour la forme d'onde ; vide pendant le calcul.
    private(set) var peaks: [Float] = []
    /// Segment en cours de lecture.
    private(set) var activeSegmentID: UUID?
    /// Mot en cours dans le segment actif.
    private(set) var activeWordIndex: Int?
    /// La transcription défile pour suivre la lecture.
    var followsPlayback = true
    /// Vrai pendant que l'utilisateur fait glisser la tête de lecture.
    private(set) var isScrubbing = false
    /// Incrémenté à chaque déplacement (clic, ←/→, fin d'un glisser) : la transcription s'y recale.
    private(set) var seekCount = 0
    /// Message si l'audio ne peut pas être lu (fichier absent ou illisible) ; les commandes sont alors désactivées.
    private(set) var loadError: String?
    var canPlay: Bool { loadError == nil && loadedURL != nil }

    static let rates: [Float] = [1, 1.25, 1.5, 2]

    @ObservationIgnored private var player: AVPlayer?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    @ObservationIgnored private var itemStatusObservation: NSKeyValueObservation?
    @ObservationIgnored private var timeControlObservation: NSKeyValueObservation?
    private var loadedURL: URL?
    @ObservationIgnored private var peaksTask: Task<Void, Never>?
    @ObservationIgnored private var durationTask: Task<Void, Never>?
    @ObservationIgnored private var timeline = PlaybackTimeline.empty

    // Volontairement vide : SwiftUI peut évaluer l'initialiseur d'un @State plusieurs fois.
    init() {}

    isolated deinit {
        if let timeObserver { player?.removeTimeObserver(timeObserver) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        itemStatusObservation?.invalidate()
        timeControlObservation?.invalidate()
        peaksTask?.cancel()
        durationTask?.cancel()
        player?.pause()
    }

    // MARK: - Chargement

    /// Charge un fichier ; ne fait rien si c'est déjà celui-là.
    func load(_ url: URL, knownDuration: TimeInterval?) {
        guard url != loadedURL else { return }
        pause()
        loadedURL = url
        loadError = nil

        let player = player ?? makePlayer()
        guard FileManager.default.fileExists(atPath: url.path) else {
            player.replaceCurrentItem(with: nil)
            loadError = String(localized: "Lecture impossible : fichier audio introuvable")
            currentTime = 0
            duration = knownDuration ?? 0
            peaks = []
            updateActive(at: 0)
            return
        }
        let item = AVPlayerItem(url: url)
        player.replaceCurrentItem(with: item)

        // État réel de l'élément : un fichier corrompu passe en .failed.
        itemStatusObservation?.invalidate()
        itemStatusObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            let failed = item.status == .failed
            Task { @MainActor [weak self] in
                guard let self, failed, self.player?.currentItem === item else { return }
                self.loadError = String(localized: "Lecture impossible : l'audio est illisible")
                self.isPlaying = false
            }
        }

        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.didReachEnd() }
        }

        currentTime = 0
        duration = knownDuration ?? 0
        peaks = []
        updateActive(at: 0)

        durationTask?.cancel()
        durationTask = Task { [weak self] in
            guard let seconds = try? await AVURLAsset(url: url).load(.duration).seconds,
                  seconds.isFinite, seconds > 0
            else { return }
            self?.duration = seconds
        }

        peaksTask?.cancel()
        peaksTask = Task { [weak self] in
            let peaks = await WaveformLoader.cachedPeaks(of: url, count: 800)
            guard !Task.isCancelled else { return }
            self?.peaks = peaks
        }
    }

    /// Segments de la transcription, pour savoir quel segment et quel mot surligner.
    func setTimeline(_ segments: [TranscriptSegment]) {
        timeline = PlaybackTimeline(segments: segments)
        updateActive(at: currentTime)
    }

    // MARK: - Commandes

    func togglePlayPause() {
        isPlaying ? pause() : play()
    }

    func play() {
        guard canPlay, let player, player.currentItem != nil else { return }
        if duration > 0, currentTime >= duration - 0.05 {
            seek(to: 0)
        }
        player.playImmediately(atRate: rate)
        isPlaying = true
    }

    func pause() {
        player?.pause()
        isPlaying = false
    }

    func seek(to time: TimeInterval, andPlay shouldPlay: Bool = false) {
        guard canPlay else { return }
        let target = clamp(time)
        currentTime = target
        seekCount &+= 1
        updateActive(at: target)
        player?.seek(
            to: CMTime(seconds: target, preferredTimescale: 600),
            toleranceBefore: .zero, toleranceAfter: .zero
        )
        if shouldPlay, !isPlaying { play() }
    }

    func skip(by delta: TimeInterval) {
        seek(to: currentTime + delta)
    }

    func setRate(_ newRate: Float) {
        rate = newRate
        if isPlaying { player?.rate = newRate }
    }

    /// Pendant un glisser sur la forme d'onde : déplace la tête sans saccader le son.
    func scrub(to time: TimeInterval) {
        guard canPlay else { return }
        isScrubbing = true
        currentTime = clamp(time)
        updateActive(at: currentTime)
    }

    func endScrub(at time: TimeInterval) {
        isScrubbing = false
        seek(to: time)
    }

    // MARK: - Interne

    private func makePlayer() -> AVPlayer {
        let player = AVPlayer()
        player.actionAtItemEnd = .pause
        // isPlaying suit la vraie lecture (pause système, fin de fichier, erreur…).
        timeControlObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            let paused = player.timeControlStatus == .paused
            Task { @MainActor [weak self] in
                guard let self, paused, self.isPlaying, !self.isScrubbing else { return }
                // Une pause demandée par l'app a déjà mis isPlaying à false ; ici on rattrape les autres.
                if self.player?.rate == 0 { self.isPlaying = false }
            }
        }
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 30), queue: .main
        ) { [weak self] time in
            let seconds = time.seconds
            MainActor.assumeIsolated { self?.tick(seconds) }
        }
        self.player = player
        return player
    }

    private func tick(_ seconds: TimeInterval) {
        guard isPlaying, !isScrubbing, seconds.isFinite else { return }
        currentTime = seconds
        updateActive(at: seconds)
    }

    private func didReachEnd() {
        isPlaying = false
        currentTime = duration
    }

    private func clamp(_ time: TimeInterval) -> TimeInterval {
        let upper = duration > 0 ? duration : .greatestFiniteMagnitude
        return min(max(0, time), upper)
    }

    private func updateActive(at time: TimeInterval) {
        let location = timeline.locate(time)
        if location?.segment != activeSegmentID { activeSegmentID = location?.segment }
        if location?.word != activeWordIndex { activeWordIndex = location?.word }
    }
}

/// Index des débuts de segments et de mots, pour retrouver rapidement ce qui est lu.
nonisolated struct PlaybackTimeline: Sendable {
    var ids: [UUID] = []
    var starts: [TimeInterval] = []
    var ends: [TimeInterval] = []
    var wordStarts: [[TimeInterval]] = []

    static let empty = PlaybackTimeline()

    init() {}

    init(segments: [TranscriptSegment]) {
        let sorted = segments.sorted { $0.start < $1.start }
        ids = sorted.map(\.id)
        starts = sorted.map(\.start)
        ends = sorted.map(\.end)
        wordStarts = sorted.map { $0.words.map(\.start) }
    }

    /// Segment (et mot) lus à l'instant `time`. Nil dans les silences de plus d'une seconde.
    func locate(_ time: TimeInterval) -> (segment: UUID, word: Int?)? {
        guard let index = Self.lastIndex(in: starts, notAfter: time), time <= ends[index] + 1.0 else {
            return nil
        }
        let word = Self.lastIndex(in: wordStarts[index], notAfter: time)
        return (ids[index], word)
    }

    /// Dernier index dont la valeur est ≤ `value` (tableau trié).
    static func lastIndex(in values: [TimeInterval], notAfter value: TimeInterval) -> Int? {
        var low = 0
        var high = values.count - 1
        var found: Int?
        while low <= high {
            let mid = (low + high) / 2
            if values[mid] <= value {
                found = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return found
    }
}
