import SwiftUI

/// Carte « Transcrire » : choix du moteur, de la langue et du nombre de speakers.
struct TranscribeCard: View {
    enum Style { case card, sheet }

    let recording: Recording
    var style: Style = .card
    var note: String?
    /// Appelé une fois la transcription lancée.
    var onStarted: () -> Void = {}

    @Environment(EngineRegistry.self) private var engines
    @Environment(TranscriptionCoordinator.self) private var coordinator
    @Environment(LibraryStore.self) private var store

    /// Langue par défaut des Réglages : seulement lue ici, jamais réécrite depuis la carte.
    @AppStorage("transcription.languageCode") private var defaultLanguageCode = ""
    /// Choix faits pour ce fichier uniquement (nil = valeur par défaut).
    @State private var chosenLanguageCode: String?
    @State private var expectedSpeakers = 0
    @State private var selectedEngineID: String?
    /// Contexte facultatif (sujet, noms…), enregistré dans `recording.context`.
    @State private var contextDraft = ""

    private var languageCode: String { chosenLanguageCode ?? defaultLanguageCode }

    var body: some View {
        VStack(spacing: 22) {
            header

            VStack(spacing: 8) {
                ForEach(engines.descriptors) { descriptor in
                    EngineOptionRow(
                        descriptor: descriptor,
                        isSelected: descriptor.id == effectiveEngineID
                    ) {
                        withAnimation(Theme.snappy) { selectedEngineID = descriptor.id }
                    }
                }
            }

            HStack(spacing: 12) {
                Picker(selection: Binding(get: { languageCode }, set: { chosenLanguageCode = $0 })) {
                    ForEach(TranscriptionLanguages.all, id: \.code) { language in
                        Text(language.name).tag(language.code)
                    }
                } label: {
                    Label("Langue", systemImage: "globe")
                }
                Picker(selection: $expectedSpeakers) {
                    Text("Auto").tag(0)
                    Divider()
                    Text("1 (une seule personne)").tag(1)
                    ForEach(2...10, id: \.self) { count in
                        Text("\(count)").tag(count)
                    }
                } label: {
                    Label("Speakers", systemImage: "person.2")
                }
            }
            .pickerStyle(.menu)
            .labelStyle(.titleAndIcon)
            .fixedSize()

            ContextField(text: $contextDraft, onCommit: commitContext)
                .help("Facultatif : aide la relecture à reconnaître les noms et les sujets. Pour la transcription, ajoute les noms au glossaire.")

            VStack(spacing: 10) {
                Button(action: start) {
                    Label("Transcrire", systemImage: "waveform")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .controlSize(.extraLarge)
                .keyboardShortcut(.defaultAction)
                .disabled(!canStart)

                if needsEngineChoice {
                    // Rien de présélectionné : les seuls moteurs utilisables sont en ligne et aucun n'est le défaut.
                    Text("Choisis un moteur : rien ne part en ligne sans ton accord.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .transition(.opacity)
                }

                if let note {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
            }
        }
        .padding(style == .card ? 28 : 0)
        .frame(maxWidth: 460)
        .background {
            if style == .card {
                RoundedRectangle(cornerRadius: 26, style: .continuous)
                    .fill(Theme.cardFill)
                    .shadow(color: .black.opacity(0.06), radius: 18, y: 8)
                    .overlay {
                        RoundedRectangle(cornerRadius: 26, style: .continuous)
                            .strokeBorder(.separator.opacity(0.6))
                    }
            }
        }
        .onAppear {
            if selectedEngineID == nil { selectedEngineID = engines.preferredEngineID }
            contextDraft = recording.context ?? ""
        }
        .onChange(of: recording.context) { _, context in
            if ReviewNavigation.normalizedContext(context) != ReviewNavigation.normalizedContext(contextDraft) {
                contextDraft = context ?? ""
            }
        }
        .onDisappear(perform: commitContext)
    }

    private func commitContext() {
        let value = ReviewNavigation.normalizedContext(contextDraft)
        guard value != ReviewNavigation.normalizedContext(recording.context) else { return }
        store.modify(recording.id) { $0.context = value }
    }

    private var header: some View {
        VStack(spacing: 10) {
            MascotView(size: style == .card ? 84 : 64, mood: .idle)
            VStack(spacing: 4) {
                Text(style == .card ? "Prêt à transcrire" : "Retranscrire")
                    .font(.title2.weight(.semibold))
                Text(recordingSummary)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }

    private var recordingSummary: String {
        guard let duration = recording.duration else { return recording.title }
        return "\(recording.title) · \(TimeFormat.duration(duration))"
    }

    private var effectiveEngineID: String? {
        selectedEngineID ?? engines.preferredEngineID
    }

    private var canStart: Bool {
        guard let id = effectiveEngineID else { return false }
        return engines.descriptor(id)?.isAvailable == true
    }

    /// Des moteurs sont utilisables mais aucun n'est choisi (voir `EngineRegistry.preferredEngine`).
    private var needsEngineChoice: Bool {
        !canStart && engines.descriptors.contains(where: \.isAvailable)
    }

    private func start() {
        guard canStart, let engineID = effectiveEngineID else { return }
        // Le contexte est enregistré avant de lancer (la relecture qui suit s'en sert), même en cours de saisie.
        commitContext()
        // Les choix de la carte ne valent que pour ce fichier : les réglages par défaut ne changent pas.
        let options = TranscriptionOptions(
            languageCode: languageCode.isEmpty ? nil : languageCode,
            expectedSpeakers: expectedSpeakers == 0 ? nil : expectedSpeakers
        )
        withAnimation(Theme.spring) {
            coordinator.start(recording.id, engineID: engineID, options: options)
        }
        onStarted()
    }
}

/// Un moteur sélectionnable dans la carte.
private struct EngineOptionRow: View {
    let descriptor: EngineDescriptor
    let isSelected: Bool
    var onSelect: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 12) {
                Image(systemName: descriptor.isLocal ? "laptopcomputer" : "cloud.fill")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(isSelected ? Color.white : Color.accentColor)
                    .frame(width: 34, height: 34)
                    .background(
                        Circle().fill(isSelected ? Color.accentColor : Color.accentColor.opacity(0.14))
                    )

                VStack(alignment: .leading, spacing: 2) {
                    Text(descriptor.name)
                        .font(.headline)
                    if let reason = descriptor.unavailableReason {
                        Text(reason)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    } else {
                        Text(descriptor.subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer(minLength: 8)

                if !descriptor.isAvailable {
                    SettingsLink {
                        Text("Ouvrir les Réglages")
                    }
                    .controlSize(.small)
                    .buttonStyle(.glass)
                } else {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(isSelected ? Color.accentColor : Color.secondary.opacity(0.5))
                        .contentTransition(.symbolEffect(.replace))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .background {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(isSelected ? Color.accentColor.opacity(0.10) : Color.primary.opacity(isHovered ? 0.06 : 0.035))
            }
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(isSelected ? Color.accentColor.opacity(0.55) : .clear, lineWidth: 1.5)
            }
        }
        .buttonStyle(.plain)
        .opacity(descriptor.isAvailable ? 1 : 0.7)
        .onHover { isHovered = $0 }
        .animation(Theme.snappy, value: isHovered)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
