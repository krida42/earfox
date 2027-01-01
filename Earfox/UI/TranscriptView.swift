import AppKit
import SwiftUI

/// La transcription, présentée comme un document, synchronisée avec le lecteur.
/// Les propositions de la relecture sont marquées dans le texte ; un clic ouvre leur carte sous le paragraphe.
struct TranscriptView: View {
    let recording: Recording
    let transcript: Transcript
    /// Relecture de cette transcription, s'il y en a une.
    var review: Review?
    let player: PlayerModel
    /// Erreur d'une retranscription ratée (la transcription affichée est la précédente).
    var failureMessage: String?
    /// Captures d'écran : force l'affichage des mots retirés (⌥ maintenue) en vue Propre.
    var showsRemovedWords: Bool?
    var onRetranscribe: () -> Void

    @Environment(AppState.self) private var appState
    @Environment(FormattingCoordinator.self) private var formatter
    @State private var optionKey = OptionKeyMonitor()
    /// Mise en page des tours de la vue Propre, refaite seulement pour les tours qui changent.
    @State private var cleanLayouts = CleanLayoutCache()
    /// Suivi pour refaire l'aperçu propre quand le réglage change (Réglages › Relecture).
    @AppStorage(FormattingSettings.removeLexicalTicsKey) private var removeLexicalTics = false

    var body: some View {
        let mode = appState.transcriptViewMode
        let rows = rows(for: mode)
        let colors = speakerColors
        let openItem = mode == .reviewed ? appState.openReviewItemID.flatMap { review?.item($0) } : nil
        let pendingCount = review?.pendingCount ?? 0
        // Il reste une autre proposition à vérifier que celle ouverte.
        let hasNext = pendingCount > ((openItem?.needsAttention ?? false) ? 1 : 0)

        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    TranscriptHeader(
                        recording: recording,
                        transcript: transcript,
                        review: review,
                        player: player,
                        failureMessage: failureMessage,
                        onRetranscribe: onRetranscribe,
                        onOpenNext: openNext
                    )
                    .padding(.bottom, 18)

                    // Identité par tour (pas par position) : un tour qui apparaît ou disparaît (⌥ en vue Propre)
                    // ne décale pas les autres, et le défilement ne saute pas.
                    ForEach(rows, id: \.segment.id) { row in
                        let segment = row.segment
                        let speaker = recording.speaker(segment.speakerID)
                        let rowOpenItem = openItem?.segmentID == segment.id ? openItem : nil
                        if row.isEmpty {
                            // Tour sans rien à montrer (que des « euh ») : gardé, de hauteur nulle.
                            Color.clear
                                .frame(height: 0)
                                .accessibilityHidden(true)
                                .id(segment.id)
                        } else {
                            SegmentRow(
                                segment: segment,
                                content: row.content,
                                speaker: speaker,
                                color: colors[segment.speakerID] ?? Theme.speakerColor(0),
                                startsTurn: row.startsTurn,
                                player: player,
                                openItem: rowOpenItem,
                                card: rowOpenItem.map { item in
                                    ReviewCard(
                                        item: item,
                                        recordingID: recording.id,
                                        words: segment.words,
                                        speakerName: speaker?.displayName ?? String(localized: "Speaker"),
                                        player: player,
                                        hasNext: hasNext,
                                        onNext: openNext,
                                        onClose: closeCard
                                    )
                                },
                                onOpenItem: mode == .clean ? openFromCleanView : toggleCard
                            )
                            .id(segment.id)
                        }
                    }
                }
                .padding(.horizontal, 28)
                .padding(.top, 24)
                .padding(.bottom, 40)
                .frame(maxWidth: Theme.readingWidth)
                .frame(maxWidth: .infinity)
            }
            .background { ScrollFollower(proxy: proxy, player: player) }
            .background {
                // ⌘↩ : proposition suivante à vérifier (la vue passe en Relu). Raccourci hors de la liste
                // paresseuse, pour qu'il reste actif quand l'en-tête n'est plus à l'écran.
                if pendingCount > 0 {
                    Button("Proposition suivante à vérifier", action: openNext)
                        .keyboardShortcut(.return, modifiers: .command)
                        .opacity(0)
                        .frame(width: 0, height: 0)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .onScrollPhaseChange { _, phase in
                if phase == .interacting, player.followsPlayback {
                    withAnimation(Theme.snappy) { player.followsPlayback = false }
                }
            }
            .onChange(of: appState.reviewScrollRequest) { _, request in
                guard let request else { return }
                // Aller voir une proposition : la transcription arrête de suivre la lecture.
                if player.isPlaying, player.followsPlayback { player.followsPlayback = false }
                withAnimation(Theme.spring) {
                    proxy.scrollTo(request.segmentID, anchor: UnitPoint(x: 0.5, y: 0.22))
                }
            }
        }
        .animation(Theme.snappy, value: optionKey.isPressed)
        .onChange(of: mode == .clean, initial: true) { _, isClean in
            // ⌥ n'est suivie qu'en vue Propre ; son état est relu à chaque apparition.
            if isClean { optionKey.start() } else { optionKey.stop() }
        }
        // Transcription chargée et affichée : ⌘E et ⇧⌘C s'activent (valeur observée par les commandes).
        .onChange(of: recording.id, initial: true) { previous, id in
            if previous != id { appState.transcriptHidden(previous) }
            appState.transcriptShown(id)
        }
        .onDisappear {
            optionKey.stop()
            appState.transcriptHidden(recording.id)
        }
    }

    private var speakerColors: [String: Color] {
        Dictionary(uniqueKeysWithValues: recording.speakers.map { ($0.id, Theme.speakerColor($0.colorIndex)) })
    }

    /// Une ligne de la transcription : un tour de parole et ce qu'il affiche dans la vue choisie.
    private struct Row {
        var segment: TranscriptSegment
        var content: SegmentRow.Content
        /// Rien à montrer dans cette vue (un tour qui n'avait que des « euh », en vue Propre) : ligne de hauteur nulle.
        var isEmpty = false
        /// Premier tour visible d'une suite du même speaker : avatar et nom.
        var startsTurn = false
    }

    private func rows(for mode: TranscriptViewMode) -> [Row] {
        var rows: [Row]
        switch mode {
        case .raw:
            rows = transcript.segments.map { Row(segment: $0, content: .reviewed($0.words.indices.map { .word(index: $0) })) }
        case .reviewed:
            let itemsBySegment = review.map { Dictionary(grouping: $0.items, by: \.segmentID) } ?? [:]
            rows = transcript.segments.map {
                Row(segment: $0, content: .reviewed(Self.pieces(of: $0, review: review, items: itemsBySegment[$0.id])))
            }
        case .clean:
            _ = removeLexicalTics
            let showsRemoved = showsRemovedWords ?? optionKey.isPressed
            let formatted = formatter.formatted(for: recording.id)
                ?? formatter.rulesPreview(for: recording.id)
                ?? FormattingEngine.rulesOnly(transcript: transcript, review: review, options: FormattingSettings.options)
            let turns = Dictionary(formatted.turns.map { ($0.segmentID, $0.tokens) }, uniquingKeysWith: { first, _ in first })
            var items: [UUID: [ReviewItem]]?
            rows = transcript.segments.map { segment in
                let tokens: [FormattedToken]
                if let found = turns[segment.id] {
                    tokens = found
                } else {
                    let byTurn = items ?? ReviewedText.itemsBySegment(ReviewedText.applicableReview(review, for: transcript))
                    items = byTurn
                    tokens = FormattingRules.apply(
                        to: ReviewedText.words(of: segment, items: byTurn[segment.id] ?? []),
                        languageCode: transcript.languageCode, options: formatted.options
                    )
                }
                // Mise en page gardée d'un affichage à l'autre (par tour et par état de ⌥).
                let blocks = cleanLayouts.blocks(
                    for: segment.id, tokens: tokens, languageCode: transcript.languageCode, showsRemoved: showsRemoved
                )
                return Row(segment: segment, content: .clean(blocks), isEmpty: blocks.isEmpty)
            }
        }
        let starts = Self.turnStarts(rows.map { (speakerID: $0.segment.speakerID, isEmpty: $0.isEmpty) })
        for index in rows.indices { rows[index].startsTurn = starts[index] }
        return rows
    }

    /// Tours qui montrent l'avatar et le nom : le premier tour visible de chaque suite du même speaker. Un tour vide
    /// (de hauteur nulle) ne coupe pas la suite et ne montre rien.
    nonisolated static func turnStarts(_ rows: [(speakerID: String, isEmpty: Bool)]) -> [Bool] {
        var lastSpeaker: String?
        return rows.map { row in
            guard !row.isEmpty else { return false }
            defer { lastSpeaker = row.speakerID }
            return row.speakerID != lastSpeaker
        }
    }

    /// Morceaux d'un tour de parole : mots bruts et propositions de la relecture.
    private static func pieces(of segment: TranscriptSegment, review: Review?, items: [ReviewItem]?) -> [ReviewedPiece] {
        guard var review, let items, !items.isEmpty else {
            return segment.words.indices.map { .word(index: $0) }
        }
        review.items = items
        return review.pieces(for: segment)
    }

    private func toggleCard(_ id: UUID) {
        withAnimation(Theme.spring) {
            if appState.openReviewItemID == id {
                appState.closeReviewItem()
            } else if let item = review?.item(id) {
                appState.openReviewItem(item, scroll: false)
            }
        }
    }

    /// Clic sur un mot corrigé en vue Propre : retour en vue Relu, sur sa carte.
    private func openFromCleanView(_ id: UUID) {
        guard let item = review?.item(id) else { return }
        withAnimation(Theme.spring) { appState.openReviewItem(item, scroll: true) }
    }

    private func closeCard() {
        withAnimation(Theme.spring) { appState.closeReviewItem() }
    }

    private func openNext() {
        guard let review,
              let next = ReviewNavigation.nextAttentionItem(after: appState.openReviewItemID, in: review, transcript: transcript)
        else { return }
        withAnimation(Theme.spring) { appState.openReviewItem(next, scroll: true) }
    }
}

/// Fait défiler la transcription pour suivre la lecture.
/// Vue séparée : elle seule dépend du segment actif, pas toute la liste.
private struct ScrollFollower: View {
    let proxy: ScrollViewProxy
    let player: PlayerModel

    var body: some View {
        Color.clear
            .onChange(of: player.activeSegmentID) { _, id in
                guard player.isPlaying else { return }
                scroll(to: id)
            }
            .onChange(of: player.followsPlayback) { _, follows in
                if follows { scroll(to: player.activeSegmentID) }
            }
            // Démarrage de la lecture et déplacement (clic, glisser, ←/→) : on va au segment courant,
            // même s'il n'a pas changé depuis la dernière fois.
            .onChange(of: player.isPlaying) { _, playing in
                if playing { scroll(to: player.activeSegmentID) }
            }
            .onChange(of: player.seekCount) {
                scroll(to: player.activeSegmentID)
            }
    }

    private func scroll(to id: UUID?) {
        guard player.followsPlayback, let id else { return }
        withAnimation(Theme.spring) { proxy.scrollTo(id, anchor: UnitPoint(x: 0.5, y: 0.3)) }
    }
}

// MARK: - En-tête

private struct TranscriptHeader: View {
    let recording: Recording
    let transcript: Transcript
    var review: Review?
    let player: PlayerModel
    var failureMessage: String?
    var onRetranscribe: () -> Void
    var onOpenNext: () -> Void

    @Environment(LibraryStore.self) private var store
    @Environment(ReviewCoordinator.self) private var reviewer
    @Environment(AppState.self) private var appState
    @State private var draftTitle = ""
    @State private var isEditingTitle = false
    @FocusState private var isTitleFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let failureMessage {
                Label {
                    Text("La nouvelle transcription a échoué : \(failureMessage) La précédente est conservée.")
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
                .font(.callout)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            HStack(alignment: .firstTextBaseline, spacing: 10) {
                // Le titre n'est un champ de saisie qu'après un clic : sinon macOS lui donne le focus
                // à l'ouverture de la fenêtre, et Espace ne lance plus la lecture.
                if isEditingTitle {
                    TextField("Titre", text: $draftTitle, axis: .vertical)
                        .textFieldStyle(.plain)
                        .font(.largeTitle.weight(.bold))
                        .focused($isTitleFocused)
                        .onSubmit(commitTitle)
                        .onExitCommand {
                            draftTitle = recording.title
                            isEditingTitle = false
                        }
                        .onChange(of: isTitleFocused) { _, focused in
                            if !focused { commitTitle() }
                        }
                        .onAppear { isTitleFocused = true }
                } else {
                    Text(recording.title)
                        .font(.largeTitle.weight(.bold))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            draftTitle = recording.title
                            isEditingTitle = true
                        }
                        .help("Clique pour renommer")
                }

                Menu {
                    Button("Retranscrire…", systemImage: "arrow.clockwise", action: onRetranscribe)
                    if review != nil {
                        Button("Relire à nouveau", systemImage: "sparkles") {
                            withAnimation(Theme.spring) { reviewer.start(recording.id) }
                        }
                        .disabled(!reviewer.isReady || reviewer.state(for: recording.id).isRunning)
                    }
                    Button("Afficher dans le Finder", systemImage: "folder") {
                        NSWorkspace.shared.activateFileViewerSelecting([store.audioURL(for: recording)])
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Plus d'options")
            }

            HStack(alignment: .center, spacing: 12) {
                metadata
                Spacer(minLength: 8)
                ViewModePicker()
            }

            switch appState.transcriptViewMode {
            case .reviewed:
                ReviewStatusRow(recordingID: recording.id, review: review, onOpenNext: onOpenNext)
                    .transition(.blurReplace)
            case .clean:
                FormattingStatusRow(recordingID: recording.id)
                    .transition(.blurReplace)
            case .raw:
                Label("Tel que sorti du moteur, sans relecture ni mise en forme.", systemImage: "waveform")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .transition(.blurReplace)
            }

            let untranscribed = transcript.untranscribedPassages.count
            if untranscribed > 0 {
                UntranscribedNote(count: untranscribed)
            }
            if let echo = recording.echoRemoval, echo.count > 0 {
                EchoRemovalNote(recording: recording, removal: echo, player: player)
            }

            SpeakerChips(recording: recording, transcript: transcript)
        }
        .animation(Theme.spring, value: appState.transcriptViewMode)
        .onAppear { draftTitle = recording.title }
        .onChange(of: recording.title) { _, title in
            if !isTitleFocused { draftTitle = title }
        }
    }

    private var metadata: some View {
        HStack(spacing: 8) {
            Text(recording.createdAt.formatted(.dateTime.weekday(.wide).day().month(.wide).hour().minute()))
            if let duration = recording.duration {
                Text("·")
                Text(TimeFormat.duration(duration))
            }
            if let language = languageName {
                Text("·")
                Text(language)
            }
            Label(
                recording.engineName ?? transcript.engineName,
                systemImage: transcript.engineID.hasPrefix("local") ? "laptopcomputer" : "cloud"
            )
            .font(.caption.weight(.medium))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(.quaternary.opacity(0.6), in: Capsule())
            .padding(.leading, 4)
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }

    private var languageName: String? {
        guard let code = recording.languageCode ?? transcript.languageCode else { return nil }
        return Locale.current.localizedString(forLanguageCode: code)?.capitalized(with: .current)
    }

    private func commitTitle() {
        guard isEditingTitle else { return }
        let trimmed = draftTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            draftTitle = recording.title
        } else if trimmed != recording.title {
            store.rename(recording.id, to: trimmed)
        }
        isEditingTitle = false
    }
}

/// Note discrète quand des passages parlés n'ont pas pu être transcrits (pastilles dans le texte).
private struct UntranscribedNote: View {
    let count: Int

    var body: some View {
        Label {
            Text(count == 1
                ? String(localized: "Un passage n'a pas pu être transcrit : clique sur sa pastille pour l'écouter.")
                : String(localized: "\(count) passages n'ont pas pu être transcrits : clique sur leur pastille pour les écouter."))
        } icon: {
            Image(systemName: "waveform.badge.exclamationmark")
        }
        .font(.callout)
        .foregroundStyle(.secondary)
    }
}

/// Mention discrète de l'écho retiré à la fusion d'un appel (« 12 mots d'écho retirés ») : rien ne disparaît sans
/// trace. Au survol, ce que c'est et les moments concernés ; au clic, le détail, chaque moment réécoutable et les
/// pistes d'origine (`tracks/`) dans le Finder.
struct EchoRemovalNote: View {
    let recording: Recording
    let removal: EchoRemoval
    let player: PlayerModel

    @Environment(LibraryStore.self) private var store
    @State private var showsDetails = false

    /// Moments listés au plus dans le détail.
    static let listedMoments = 30

    var body: some View {
        Button {
            showsDetails.toggle()
        } label: {
            Label {
                Text(Self.title(count: removal.count))
            } icon: {
                Image(systemName: "speaker.wave.2.bubble")
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .pointerStyle(.link)
        .help(Self.summary(removal))
        .popover(isPresented: $showsDetails, arrowEdge: .bottom) { details }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Écho retiré")
                .font(.headline)
            Text("Le micro a aussi capté le son de l'appel : ces mots répétaient l'autre voix au même moment. Ils sont retirés de la transcription, rien n'est perdu : les pistes d'origine et leur transcription sont gardées dans le dossier « tracks » de l'enregistrement.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if !removal.ranges.isEmpty {
                Text("Moments concernés")
                    .font(.subheadline.weight(.semibold))
                FlowLayout(spacing: 6, lineSpacing: 6) {
                    ForEach(Array(removal.ranges.prefix(Self.listedMoments).enumerated()), id: \.offset) { _, range in
                        Button {
                            player.followsPlayback = true
                            player.seek(to: range.lowerBound, andPlay: true)
                        } label: {
                            Text(verbatim: Self.moment(range))
                                .font(.callout.monospacedDigit())
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.primary.opacity(0.06), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .pointerStyle(.link)
                        .help("Écouter ce moment")
                    }
                }
                if removal.ranges.count > Self.listedMoments {
                    Text("et \(removal.ranges.count - Self.listedMoments) autres")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Button("Afficher les pistes dans le Finder", systemImage: "folder") {
                let folder = store.folderURL(for: recording.id)
                let tracks = folder.appending(path: RecordingFiles.tracksFolder, directoryHint: .isDirectory)
                let target = FileManager.default.fileExists(atPath: tracks.path) ? tracks : folder
                NSWorkspace.shared.activateFileViewerSelecting([target])
            }
            .buttonStyle(.link)
            .font(.callout)
        }
        .padding(16)
        .frame(width: 340, alignment: .leading)
    }

    /// « 1 mot d'écho retiré », « 12 mots d'écho retirés ».
    static func title(count: Int) -> String {
        count == 1 ? String(localized: "1 mot d'écho retiré") : String(localized: "\(count) mots d'écho retirés")
    }

    /// « 0:42–0:45 ».
    static func moment(_ range: ClosedRange<TimeInterval>) -> String {
        "\(TimeFormat.clock(range.lowerBound))–\(TimeFormat.clock(range.upperBound))"
    }

    /// Bulle d'aide : ce que c'est, où sont les pistes, et les premiers moments.
    static func summary(_ removal: EchoRemoval, limit: Int = 8) -> String {
        let explanation = String(localized: "Le micro répétait l'appel à ces moments : ces mots sont retirés. Les pistes d'origine sont gardées dans « tracks ».")
        guard !removal.ranges.isEmpty else { return explanation }
        var moments = removal.ranges.prefix(limit).map(moment).joined(separator: ", ")
        if removal.ranges.count > limit { moments += ", …" }
        return explanation + "\n" + moments
    }
}

/// Brut · Relu · Propre : petit sélecteur segmenté, choix gardé d'un lancement à l'autre.
private struct ViewModePicker: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        Picker("Vue", selection: Bindable(appState).transcriptViewMode) {
            ForEach(TranscriptViewMode.allCases) { mode in
                Text(mode.title)
                    .help(mode.help)
                    .tag(mode)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.small)
        .fixedSize()
        .help("Version du texte affichée")
    }
}

// MARK: - Speakers

/// Puces des speakers ; un clic permet de les nommer.
private struct SpeakerChips: View {
    let recording: Recording
    let transcript: Transcript

    var body: some View {
        let talkTimes = talkTimeBySpeaker
        VStack(alignment: .leading, spacing: 8) {
            FlowLayout(spacing: 8, lineSpacing: 8) {
                ForEach(recording.speakers) { speaker in
                    SpeakerChip(
                        speaker: speaker,
                        recordingID: recording.id,
                        talkTime: talkTimes[speaker.id] ?? 0
                    )
                }
            }
            if !recording.speakers.isEmpty, !recording.speakers.contains(where: \.isNamed) {
                Text("Clique sur un speaker pour lui donner un nom (facultatif).")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .transition(.opacity)
            }
        }
        .animation(Theme.spring, value: recording.speakers)
    }

    private var talkTimeBySpeaker: [String: TimeInterval] {
        transcript.segments.reduce(into: [:]) { totals, segment in
            totals[segment.speakerID, default: 0] += max(0, segment.end - segment.start)
        }
    }
}

private struct SpeakerChip: View {
    let speaker: Speaker
    let recordingID: UUID
    let talkTime: TimeInterval

    @Environment(LibraryStore.self) private var store
    @State private var isEditing = false
    @State private var isHovered = false

    var body: some View {
        let color = Theme.speakerColor(speaker.colorIndex)
        Button {
            isEditing = true
        } label: {
            HStack(spacing: 6) {
                SpeakerAvatar(speaker: speaker, color: color, size: 20)
                Text(speaker.displayName)
                    .font(.callout.weight(.medium))
                    .contentTransition(.interpolate)
            }
            .padding(.leading, 4)
            .padding(.trailing, 11)
            .padding(.vertical, 4)
            .background(color.opacity(isHovered ? 0.22 : 0.14), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(Theme.snappy, value: isHovered)
        .help("Renommer ce speaker")
        .popover(isPresented: $isEditing, arrowEdge: .bottom) {
            RenameSpeakerPopover(speaker: speaker, talkTime: talkTime) { name in
                withAnimation(Theme.spring) {
                    store.renameSpeaker(speaker.id, in: recordingID, to: name)
                }
                isEditing = false
            }
        }
    }
}

private struct RenameSpeakerPopover: View {
    let speaker: Speaker
    let talkTime: TimeInterval
    var onSave: (String?) -> Void

    @State private var draft = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                SpeakerAvatar(speaker: speaker, color: Theme.speakerColor(speaker.colorIndex), size: 30)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Qui est-ce ?")
                        .font(.headline)
                    Text("Parle \(TimeFormat.duration(talkTime)) au total")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            TextField(speaker.defaultLabel, text: $draft)
                .textFieldStyle(.roundedBorder)
                .focused($isFocused)
                .onSubmit { onSave(draft) }
                .frame(width: 240)
            HStack {
                if speaker.isNamed {
                    Button("Effacer le nom") { onSave(nil) }
                        .buttonStyle(.borderless)
                }
                Spacer()
                Button("OK") { onSave(draft) }
                    .keyboardShortcut(.defaultAction)
            }
            Text("Le nom change partout dans la transcription.")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .padding(16)
        .onAppear {
            draft = speaker.name ?? ""
            isFocused = true
        }
    }
}

/// Pastille ronde colorée avec l'initiale (ou le numéro) du speaker.
struct SpeakerAvatar: View {
    let speaker: Speaker?
    let color: Color
    var size: CGFloat = 32

    var body: some View {
        Circle()
            .fill(color.gradient)
            .overlay {
                Text(speaker?.initial ?? "?")
                    .font(.system(size: size * 0.45, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                    .contentTransition(.interpolate)
            }
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

// MARK: - Segments

/// Un tour de parole. Seul le segment actif lit le mot en cours, pour que la lecture reste fluide.
/// La carte de la proposition ouverte s'affiche juste sous le paragraphe.
private struct SegmentRow: View {
    /// Ce qu'affiche le tour : mots bruts et propositions de la relecture (vues Brut et Relu), ou texte propre.
    enum Content {
        case reviewed([ReviewedPiece])
        case clean([CleanTextLayout.Block])
    }

    let segment: TranscriptSegment
    let content: Content
    let speaker: Speaker?
    let color: Color
    /// Premier segment d'une suite du même speaker : on affiche l'avatar et le nom.
    let startsTurn: Bool
    let player: PlayerModel
    /// Proposition de ce tour de parole dont la carte est ouverte.
    let openItem: ReviewItem?
    let card: ReviewCard?
    var onOpenItem: (UUID) -> Void

    @State private var isHovered = false

    var body: some View {
        let isActive = player.activeSegmentID == segment.id

        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 14) {
                ZStack(alignment: .top) {
                    if startsTurn {
                        SpeakerAvatar(speaker: speaker, color: color, size: 30)
                    } else if isHovered {
                        // fixedSize : « 1:02:05 » dépasse un peu la colonne au lieu d'être tronqué.
                        timestampButton
                            .font(.caption2.monospacedDigit())
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.top, 3)
                            .transition(.opacity)
                    }
                }
                .frame(width: 34)

                VStack(alignment: .leading, spacing: 4) {
                    if startsTurn {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(speaker?.displayName ?? String(localized: "Speaker"))
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(color)
                                .contentTransition(.interpolate)
                            timestampButton
                                .font(.caption.monospacedDigit())
                        }
                    }
                    switch content {
                    case .reviewed(let pieces):
                        SegmentBody(
                            words: segment.words,
                            pieces: pieces,
                            activeWordIndex: isActive ? player.activeWordIndex : nil,
                            color: color,
                            player: player,
                            openItemID: openItem?.id,
                            onOpenItem: onOpenItem
                        )
                    case .clean(let blocks):
                        CleanSegmentBody(
                            blocks: blocks,
                            activeWordIndex: isActive ? player.activeWordIndex : nil,
                            color: color,
                            player: player,
                            onOpenItem: onOpenItem
                        )
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, startsTurn ? 12 : 4)
            .padding(.bottom, 6)
            .background {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(color.opacity(isActive ? 0.08 : 0))
            }
            .onHover { isHovered = $0 }

            if let card {
                card
                    // Aligné sur le texte : marge + colonne de l'avatar + espacement.
                    .padding(.leading, 10 + 34 + 14)
                    .padding(.trailing, 10)
                    .padding(.top, 4)
                    .padding(.bottom, 10)
                    .transition(
                        .asymmetric(
                            insertion: .opacity.combined(with: .scale(scale: 0.96, anchor: .top)).combined(with: .offset(y: -6)),
                            removal: .opacity.combined(with: .scale(scale: 0.98, anchor: .top))
                        )
                    )
            }
        }
        .animation(Theme.snappy, value: isActive)
        .animation(Theme.snappy, value: isHovered)
        .animation(Theme.spring, value: openItem?.id)
    }

    private var timestampButton: some View {
        Button {
            player.followsPlayback = true
            player.seek(to: segment.start, andPlay: true)
        } label: {
            Text(TimeFormat.clock(segment.start))
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .help("Écouter à partir d'ici")
        .pointerStyle(.link)
    }
}

/// Le contenu d'un segment : son texte, coupé par une pastille à chaque passage non transcrit.
private struct SegmentBody: View {
    let words: [TranscriptWord]
    let pieces: [ReviewedPiece]
    let activeWordIndex: Int?
    let color: Color
    let player: PlayerModel
    let openItemID: UUID?
    var onOpenItem: (UUID) -> Void

    var body: some View {
        if !words.contains(where: \.isUntranscribed) {
            text(pieces)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Self.groups(of: pieces, words: words)) { group in
                    switch group {
                    case .text(let pieces):
                        text(pieces)
                    case .untranscribed(let index):
                        UntranscribedChip(
                            passage: words[index],
                            isActive: activeWordIndex == index,
                            color: color,
                            player: player
                        )
                    }
                }
            }
        }
    }

    private func text(_ pieces: [ReviewedPiece]) -> some View {
        TranscriptText(
            words: words,
            pieces: pieces,
            activeWordIndex: activeWordIndex,
            highlight: color,
            openItemID: openItemID,
            onOpenItem: onOpenItem
        )
    }

    /// Suites de mots (et de propositions) séparées par les passages non transcrits, dans l'ordre.
    enum Group: Identifiable {
        case text([ReviewedPiece])
        case untranscribed(Int)

        var id: String {
            switch self {
            case .text(let pieces):
                switch pieces.first {
                case .word(let index): "t\(index)"
                case .item(let item): "t\(item.wordRange.lowerBound)"
                case nil: "t"
                }
            case .untranscribed(let index): "u\(index)"
            }
        }
    }

    static func groups(of pieces: [ReviewedPiece], words: [TranscriptWord]) -> [Group] {
        var groups: [Group] = []
        var run: [ReviewedPiece] = []
        for piece in pieces {
            if case .word(let index) = piece, words[index].isUntranscribed {
                if !run.isEmpty { groups.append(.text(run)) }
                run = []
                groups.append(.untranscribed(index))
            } else {
                run.append(piece)
            }
        }
        if !run.isEmpty { groups.append(.text(run)) }
        return groups
    }
}

/// Pastille discrète à la place d'un passage que le moteur n'a pas pu transcrire : un clic le fait écouter.
struct UntranscribedChip: View {
    let passage: TranscriptWord
    /// En cours de lecture.
    let isActive: Bool
    let color: Color
    let player: PlayerModel

    @State private var isHovered = false

    var body: some View {
        let range = "\(TimeFormat.clock(passage.start))–\(TimeFormat.clock(passage.end))"
        Button {
            player.followsPlayback = true
            player.seek(to: passage.start, andPlay: true)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: isActive ? "speaker.wave.2.fill" : "waveform")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(isActive ? color : .secondary)
                    .contentTransition(.symbolEffect(.replace))
                Text("Passage non transcrit · \(range)")
                    .font(.callout)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(
                Capsule().fill(isActive ? color.opacity(0.16) : Color.primary.opacity(isHovered ? 0.08 : 0.045))
            )
            .overlay(
                Capsule().strokeBorder(
                    isActive ? color.opacity(0.45) : Color.primary.opacity(0.14),
                    style: StrokeStyle(lineWidth: 1, dash: [3, 2.5])
                )
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(Theme.snappy, value: isHovered)
        .animation(Theme.snappy, value: isActive)
        .pointerStyle(.link)
        .help("Ce passage n'a pas pu être transcrit. Clique pour l'écouter.")
        .accessibilityLabel(Text("Passage non transcrit, de \(TimeFormat.clock(passage.start)) à \(TimeFormat.clock(passage.end))"))
        .accessibilityHint(Text("Écouter ce passage"))
    }
}

// MARK: - Mise en page en lignes

/// Aligne les vues de gauche à droite et passe à la ligne quand il n'y a plus de place.
struct FlowLayout: Layout {
    var spacing: CGFloat = 8
    var lineSpacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(subviews: subviews, maxWidth: proposal.width ?? .infinity)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.reduce(0) { $0 + $1.height } + lineSpacing * CGFloat(max(0, rows.count - 1))
        return CGSize(width: proposal.width ?? width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(subviews: subviews, maxWidth: bounds.width) {
            var x = bounds.minX
            for index in row.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + lineSpacing
        }
    }

    private struct Row {
        var indices: [Int] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func arrange(subviews: Subviews, maxWidth: CGFloat) -> [Row] {
        var rows: [Row] = []
        var current = Row()
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            let needed = current.indices.isEmpty ? size.width : current.width + spacing + size.width
            if needed > maxWidth, !current.indices.isEmpty {
                rows.append(current)
                current = Row()
            }
            current.width = current.indices.isEmpty ? size.width : current.width + spacing + size.width
            current.height = max(current.height, size.height)
            current.indices.append(index)
        }
        if !current.indices.isEmpty { rows.append(current) }
        return rows
    }
}
