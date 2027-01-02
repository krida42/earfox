import SwiftUI

/// Onglet « Modèles » : tous les modèles d'Earfox, par rôle. Transcription (modèles locaux à télécharger,
/// utiliser ou supprimer ; moteurs en ligne et leur clé), puis relecture et mise en forme (LLM en ligne et sur
/// le Mac). En bas, la place prise par les modèles et la place libre.
struct ModelsSettingsView: View {
    /// Ouvre un autre onglet des Réglages (Clés API, Relecture).
    var openPane: (SettingsView.Pane) -> Void = { _ in }

    @Environment(LocalModelManager.self) private var models

    private var speechModels: [LocalModelInfo] { models.catalog.filter { $0.kind == .speechToText } }
    private var diarizationModels: [LocalModelInfo] { models.catalog.filter { $0.kind == .diarization } }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 30) {
                    VStack(alignment: .leading, spacing: 16) {
                        RoleHeader(
                            title: "Transcription",
                            caption: "Transforme la voix en texte et reconnaît qui parle."
                        )
                        SubgroupHeader(title: "Sur ton Mac", systemImage: "laptopcomputer",
                                       note: "Ton audio ne quitte jamais ta machine.")
                        if models.catalog.isEmpty {
                            Text("La liste des modèles locaux n'a pas pu être chargée.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        ForEach(speechModels) { model in
                            ModelCard(model: model)
                        }
                        ForEach(diarizationModels) { model in
                            ModelCard(model: model)
                        }
                        SubgroupHeader(title: "En ligne", systemImage: "cloud",
                                       note: "L'audio est envoyé au service choisi.")
                        OnlineEnginesList(openPane: openPane)
                    }

                    VStack(alignment: .leading, spacing: 16) {
                        RoleHeader(
                            title: "Relecture et mise en forme",
                            caption: "Corrige les mots mal entendus, puis ponctue le texte."
                        )
                        LanguageModelsList(openPane: openPane)
                    }
                }
                .padding(20)
            }

            Divider()
            StorageFooter()
        }
        .onAppear { models.refresh() }
    }
}

// MARK: - Titres

private struct RoleHeader: View {
    let title: LocalizedStringKey
    let caption: LocalizedStringKey

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.title3.weight(.semibold))
            Text(caption)
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }
}

private struct SubgroupHeader: View {
    let title: LocalizedStringKey
    let systemImage: String
    var note: LocalizedStringKey?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Label(title, systemImage: systemImage)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
            if let note {
                Text(note)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.top, 4)
    }
}

// MARK: - Transcription en ligne

/// Scribe et OpenAI : leur clé, et lequel est le moteur par défaut.
private struct OnlineEnginesList: View {
    var openPane: (SettingsView.Pane) -> Void

    @Environment(EngineRegistry.self) private var engines

    var body: some View {
        VStack(spacing: 10) {
            ForEach(engines.descriptors.filter { !$0.isLocal }) { engine in
                RoleCard(systemImage: "cloud") {
                    HStack(spacing: 6) {
                        Text(verbatim: engine.name)
                            .font(.body.weight(.semibold))
                        if engines.defaultEngineID == engine.id {
                            Badge(text: "Par défaut", style: .accent)
                        }
                    }
                    Text(engine.subtitle)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } trailing: {
                    KeyStatus(isReady: engine.isAvailable) { openPane(.apiKeys) }
                }
            }
        }
    }
}

// MARK: - Relecture et mise en forme

/// Les LLM du catalogue, par fournisseur : en ligne (avec clé) puis sur le Mac (Apple Intelligence,
/// serveur local). Un clic sur un modèle le choisit pour la relecture, et pour la mise en forme si elle n'a pas le sien.
private struct LanguageModelsList: View {
    var openPane: (SettingsView.Pane) -> Void

    @Environment(ReviewCoordinator.self) private var reviewer
    @Environment(FormattingCoordinator.self) private var formatter
    @AppStorage(ReviewSettings.modelKey) private var modelID = LLMCatalog.defaultModelID
    /// Vide : la mise en forme prend le modèle de la relecture.
    @AppStorage(FormattingSettings.modelKey) private var formattingModelID = ""

    private static var providers: [APIProvider] {
        var list: [APIProvider] = []
        for model in LLMCatalog.models where !list.contains(model.provider) { list.append(model.provider) }
        return list
    }

    var body: some View {
        let online = Self.providers.filter(\.requiresKey)
        let local = Self.providers.filter { !$0.requiresKey }
        let selected = ReviewSettingsView.selectedModel(id: modelID)
        VStack(alignment: .leading, spacing: 16) {
            if selected.isRetired {
                // Modèle choisi autrefois, retiré du catalogue : rien n'est envoyé tant qu'un autre n'est pas choisi.
                Label {
                    Text(formattingModelID.isEmpty
                        ? "« \(selected.displayName) » n'est plus proposé : la relecture et la mise en forme sont en pause. Choisis un autre modèle ci-dessous."
                        : "« \(selected.displayName) » n'est plus proposé : la relecture est en pause. Choisis un autre modèle ci-dessous.")
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundStyle(.orange)
                }
                .font(.callout)
                .transition(.opacity)
            }
            SubgroupHeader(title: "En ligne", systemImage: "cloud", note: "Le texte est envoyé au service choisi.")
            VStack(spacing: 10) {
                ForEach(online) { provider in providerCard(provider) }
            }
            SubgroupHeader(title: "Sur ton Mac", systemImage: "laptopcomputer", note: "Gratuit, sans clé API.")
            VStack(spacing: 10) {
                ForEach(local) { provider in providerCard(provider) }
            }
            HStack(spacing: 14) {
                Button("Choisir dans Relecture") { openPane(.review) }
                Button("Clés API") { openPane(.apiKeys) }
            }
            .buttonStyle(.link)
            .font(.callout)
        }
        .onChange(of: modelID) {
            // La relecture et la mise en forme réévaluent leur modèle et sa clé.
            reviewer.keysRevision += 1
            formatter.keysRevision += 1
        }
    }

    /// Ce modèle fait-il la mise en forme : le sien s'il est choisi, sinon celui de la relecture.
    private func formatsText(_ model: LLMModel) -> Bool {
        model.id == (formattingModelID.isEmpty ? modelID : formattingModelID)
    }

    private func providerCard(_ provider: APIProvider) -> some View {
        let models = LLMCatalog.models.filter { $0.provider == provider }
        let readiness = models.first.map { reviewer.readiness(of: $0) } ?? .unavailable
        let icon = switch provider {
        case .appleIntelligence: "apple.intelligence"
        case .localServer: "server.rack"
        default: "sparkles"
        }
        return RoleCard(systemImage: icon) {
            Text(verbatim: provider.displayName)
                .font(.body.weight(.semibold))
            FlowLayout(spacing: 6, lineSpacing: 6) {
                ForEach(models) { model in
                    ModelChip(model: model, isSelected: model.id == modelID, formats: formatsText(model)) {
                        withAnimation(Theme.spring) { modelID = model.id }
                    }
                }
            }
            if !readiness.isReady, !provider.requiresKey, let message = readiness.message {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } trailing: {
            if provider.requiresKey {
                KeyStatus(isReady: readiness.isReady) { openPane(.apiKeys) }
            } else if provider == .localServer {
                // Son adresse se règle dans Relecture, une fois le modèle choisi.
                Button("Choisir et régler…") {
                    // Déjà choisi pour la mise en forme : on vient le régler, la relecture garde son modèle.
                    if !models.contains(where: formatsText) { modelID = LLMCatalog.localServerModelID }
                    // Cette vue disparaît aussitôt : son `onChange` ne suffirait pas.
                    reviewer.keysRevision += 1
                    formatter.keysRevision += 1
                    openPane(.review)
                }
                .buttonStyle(.bordered)
            } else {
                LocalStatus(readiness: readiness)
            }
        }
    }
}

/// Un modèle du catalogue, choisi ou non pour la relecture (coche) ou seulement pour la mise en forme (¶).
private struct ModelChip: View {
    let model: LLMModel
    let isSelected: Bool
    let formats: Bool
    var onSelect: () -> Void

    @State private var isHovered = false

    private var help: String {
        switch (isSelected, formats) {
        case (true, true): String(localized: "Utilisé pour la relecture et la mise en forme")
        case (true, false): String(localized: "Utilisé pour la relecture")
        case (false, true): String(localized: "Utilisé pour la mise en forme. Clique pour l'utiliser aussi pour la relecture.")
        case (false, false): String(localized: "\(model.detail). Clique pour l'utiliser.")
        }
    }

    private var label: String {
        switch model.provider {
        case .appleIntelligence: String(localized: "Modèle d'Apple")
        case .localServer: String(localized: "Ton modèle")
        default: model.displayName
        }
    }

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 4) {
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.caption2.weight(.bold))
                } else if formats {
                    Image(systemName: "paragraphsign")
                        .font(.caption2.weight(.bold))
                }
                Text(verbatim: label)
            }
            .font(.caption.weight(isSelected ? .semibold : .regular))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            .background(
                Capsule().fill(isSelected
                    ? AnyShapeStyle(.tint.opacity(0.14))
                    : AnyShapeStyle(Color.primary.opacity(isHovered ? 0.09 : 0.05)))
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(help)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// État de la clé d'un service en ligne : enregistrée, ou bouton pour l'ajouter.
private struct KeyStatus: View {
    let isReady: Bool
    var addKey: () -> Void

    var body: some View {
        if isReady {
            Label("Clé enregistrée", systemImage: "checkmark.circle.fill")
                .font(.callout.weight(.medium))
                .foregroundStyle(.green)
                .symbolRenderingMode(.hierarchical)
        } else {
            VStack(alignment: .trailing, spacing: 3) {
                Button("Ajouter la clé", action: addKey)
                    .buttonStyle(.bordered)
                Text("Clé manquante")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }
}

/// État d'Apple Intelligence sur ce Mac.
private struct LocalStatus: View {
    let readiness: LLMReadiness

    @Environment(\.openURL) private var openURL

    var body: some View {
        switch readiness {
        case .ready:
            Label("Prête", systemImage: "checkmark.circle.fill")
                .font(.callout.weight(.medium))
                .foregroundStyle(.green)
                .symbolRenderingMode(.hierarchical)
        case .appleIntelligenceDisabled:
            Button("Activer…") { openURL(APIProvider.appleIntelligence.keyPageURL) }
                .buttonStyle(.bordered)
        default:
            Label("Indisponible", systemImage: "exclamationmark.circle")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }
}

/// Carte d'un moteur ou d'un fournisseur : pastille, texte, et à droite son état.
private struct RoleCard<Content: View, Trailing: View>: View {
    let systemImage: String
    @ViewBuilder var content: Content
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            ZStack {
                Circle()
                    .fill(.tint.opacity(0.14))
                Image(systemName: systemImage)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.tint)
            }
            .frame(width: 38, height: 38)

            VStack(alignment: .leading, spacing: 5) {
                content
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            trailing
                .frame(minWidth: 120, alignment: .trailing)
        }
        .padding(14)
        .background {
            RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous)
                .fill(.background.secondary)
        }
        .overlay {
            RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous)
                .strokeBorder(.separator, lineWidth: 1)
        }
    }
}

// MARK: - Carte

private struct ModelCard: View {
    let model: LocalModelInfo

    @Environment(LocalModelManager.self) private var models
    @State private var confirmDelete = false
    @State private var deleteError: String?

    private var state: LocalModelState { models.state(for: model.id) }
    private var isActive: Bool { model.kind == .speechToText && models.activeSpeechModelID == model.id && models.isInstalled(model.id) }

    private var notEnoughSpace: Bool {
        guard let free = models.freeDiskBytes else { return false }
        // Marge de 1 Go pour ne pas remplir le disque à ras bord.
        return free < model.approximateSizeBytes + 1_000_000_000
    }

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            ZStack {
                Circle()
                    .fill(.tint.opacity(0.14))
                Image(systemName: model.kind == .speechToText ? "waveform" : "person.2.wave.2")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(.tint)
            }
            .frame(width: 38, height: 38)

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(model.name)
                        .font(.body.weight(.semibold))
                    if model.isRecommended {
                        Badge(text: "Recommandé", style: .accent)
                    }
                    if isActive {
                        Badge(text: "Actif", style: .green)
                            .transition(.scale(scale: 0.7).combined(with: .opacity))
                    }
                }
                Text(model.summary)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 12) {
                    Text(sizeText)
                        .fixedSize()
                    Text(model.languages)
                        .fixedSize()
                    RatingDots(label: "Vitesse", value: model.speed)
                    RatingDots(label: "Qualité", value: model.quality)
                }
                .font(.caption)
                .foregroundStyle(.secondary)

                if case .failed(let message) = state {
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .transition(.opacity)
                }
                if case .downloaded(_, let error) = state {
                    Group {
                        if let error {
                            Label(error, systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(.red)
                        } else {
                            Label("Téléchargé. Il reste à le préparer pour ton Mac (quelques minutes).", systemImage: "hourglass")
                                .foregroundStyle(.orange)
                        }
                    }
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                    .transition(.opacity)
                }
                if let deleteError {
                    Label(deleteError, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            Spacer(minLength: 8)

            actions
                .frame(minWidth: 130, alignment: .trailing)
        }
        .padding(14)
        .background {
            RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous)
                .fill(.background.secondary)
        }
        .overlay {
            RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous)
                .strokeBorder(isActive ? AnyShapeStyle(.tint.opacity(0.6)) : AnyShapeStyle(.separator), lineWidth: isActive ? 1.5 : 1)
        }
        .animation(Theme.spring, value: state)
        .animation(Theme.spring, value: isActive)
        .confirmationDialog("Supprimer \(model.name) ?", isPresented: $confirmDelete) {
            Button("Supprimer", role: .destructive) {
                do {
                    try models.delete(model.id)
                    deleteError = nil
                } catch {
                    deleteError = String(localized: "Suppression impossible : \(error.localizedDescription)")
                }
            }
        } message: {
            Text("Tu libéreras \(model.approximateSizeBytes.formatted(.byteCount(style: .file))). Tu pourras le retélécharger quand tu veux.")
        }
    }

    @ViewBuilder
    private var actions: some View {
        switch state {
        case .notInstalled, .failed:
            VStack(alignment: .trailing, spacing: 4) {
                Button {
                    models.download(model.id)
                } label: {
                    Label(isFailed ? "Réessayer" : "Télécharger", systemImage: "arrow.down.circle")
                }
                .buttonStyle(.bordered)
                .disabled(notEnoughSpace)
                if notEnoughSpace {
                    Text("Pas assez de place")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            .transition(.opacity.combined(with: .scale(scale: 0.9)))

        case .downloading(let progress):
            HStack(spacing: 8) {
                VStack(alignment: .trailing, spacing: 3) {
                    ProgressView(value: progress)
                        .progressViewStyle(.linear)
                        .frame(width: 110)
                    Text(progress.formatted(.percent.precision(.fractionLength(0))))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .contentTransition(.numericText(value: progress))
                }
                Button {
                    models.cancelDownload(model.id)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Annuler le téléchargement")
            }
            .transition(.opacity.combined(with: .scale(scale: 0.9)))

        case .preparing:
            // Compilation pour le Neural Engine : pas d'avancement mesurable, et elle ne s'interrompt pas.
            VStack(alignment: .trailing, spacing: 4) {
                ProgressView()
                    .progressViewStyle(.linear)
                    .frame(width: 110)
                Text("Préparation pour ton Mac… quelques minutes")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(width: 150, alignment: .trailing)
            .help("Earfox optimise le modèle pour la puce de ton Mac. Ça n'arrive qu'une fois.")
            .transition(.opacity.combined(with: .scale(scale: 0.9)))

        case .downloaded:
            // Bouton large : la corbeille passe dessous pour ne pas serrer la ligne d'infos du modèle.
            VStack(alignment: .trailing, spacing: 8) {
                Button("Terminer l'installation") {
                    models.finishInstallation(model.id)
                }
                .buttonStyle(.borderedProminent)
                .help("Les fichiers sont déjà là : seule la préparation pour ton Mac reste à faire.")
                deleteButton
            }
            .transition(.opacity.combined(with: .scale(scale: 0.9)))

        case .installed:
            HStack(spacing: 8) {
                if model.kind == .speechToText {
                    if isActive {
                        Label("Utilisé", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.tint)
                            .font(.callout.weight(.medium))
                    } else {
                        Button("Utiliser") {
                            withAnimation(Theme.spring) { models.activeSpeechModelID = model.id }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                } else {
                    Label("Installé", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .font(.callout.weight(.medium))
                }
                deleteButton
            }
            .transition(.opacity.combined(with: .scale(scale: 0.9)))
        }
    }

    private var deleteButton: some View {
        Button {
            confirmDelete = true
        } label: {
            Image(systemName: "trash")
        }
        .buttonStyle(.borderless)
        .help("Supprimer le modèle")
    }

    /// Place prise sur le disque une fois installé ; sinon la taille du téléchargement.
    private var sizeText: String {
        switch state {
        case .installed(let size), .downloaded(let size, _):
            String(localized: "\(size.formatted(.byteCount(style: .file))) sur le disque")
        default:
            String(localized: "\(model.approximateSizeBytes.formatted(.byteCount(style: .file))) à télécharger")
        }
    }

    private var isFailed: Bool {
        if case .failed = state { return true }
        return false
    }
}

// MARK: - Petits éléments

private struct Badge: View {
    enum Style { case accent, green }

    let text: LocalizedStringKey
    let style: Style

    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .foregroundStyle(style == .accent ? AnyShapeStyle(.tint) : AnyShapeStyle(.green))
            .background(
                Capsule().fill(style == .accent ? AnyShapeStyle(.tint.opacity(0.14)) : AnyShapeStyle(.green.opacity(0.14)))
            )
    }
}

/// « Vitesse ●●○ » — note de 1 à 3 en petits points.
private struct RatingDots: View {
    let label: LocalizedStringKey
    let value: Int

    var body: some View {
        HStack(spacing: 4) {
            Text(label)
            HStack(spacing: 2) {
                ForEach(1...3, id: \.self) { index in
                    Circle()
                        .fill(index <= value ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary))
                        .frame(width: 5, height: 5)
                }
            }
        }
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(label))
        .accessibilityValue(Text("\(value) sur 3"))
    }
}

/// Pied de l'onglet : place prise par les modèles et place libre sur le disque.
private struct StorageFooter: View {
    @Environment(LocalModelManager.self) private var models

    var body: some View {
        HStack(spacing: 16) {
            Label {
                Text("Modèles : \(models.totalInstalledBytes.formatted(.byteCount(style: .file)))")
            } icon: {
                Image(systemName: "shippingbox")
            }
            if let free = models.freeDiskBytes {
                Label {
                    Text("Libre sur le disque : \(free.formatted(.byteCount(style: .file)))")
                } icon: {
                    Image(systemName: "internaldrive")
                }
                .foregroundStyle(free < 5_000_000_000 ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
            }
            Spacer()
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .contentTransition(.numericText())
        .animation(Theme.spring, value: models.totalInstalledBytes)
    }
}
