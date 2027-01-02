import SwiftUI

/// Onglet « Relecture » : modèle, relecture automatique, mise en forme et glossaire.
struct ReviewSettingsView: View {
    /// Ouvre un autre onglet des Réglages (clé manquante → Clés API).
    var openPane: (SettingsView.Pane) -> Void

    @Environment(ReviewCoordinator.self) private var reviewer
    @Environment(FormattingCoordinator.self) private var formatter
    @Environment(GlossaryStore.self) private var glossary
    @AppStorage(ReviewSettings.modelKey) private var modelID = LLMCatalog.defaultModelID
    @AppStorage(FormattingSettings.modelKey) private var formattingModelID = ""
    @AppStorage(ReviewSettings.autoRunKey) private var autoRun = ReviewSettings.autoRunDefault
    @State private var editor: GlossaryEditorRequest?

    var body: some View {
        // Relu à chaque ajout ou retrait de clé.
        let readiness = readinessByProvider
        // Un modèle qui n'est plus au catalogue reste affiché tel quel (jamais remplacé en douce par le défaut).
        let model = Self.selectedModel(id: modelID)

        Form {
            Section {
                Picker("Modèle", selection: $modelID) {
                    ModelOptions(selected: model, readiness: readiness)
                }

                ModelStatusRow(model: model, readiness: model.isRetired ? .retired : readiness[model.provider] ?? .ready) {
                    openPane(.apiKeys)
                }

                if model.provider == .localServer {
                    LocalServerFields(onChange: refreshModels)
                }

                Toggle("Relire automatiquement après la transcription", isOn: $autoRun)
            } header: {
                Text("Relecture")
            } footer: {
                Text("Le modèle corrige les mots mal entendus (noms propres, jargon) sans jamais reformuler. Chaque changement reste visible et réversible.")
                    .foregroundStyle(.secondary)
            }

            FormattingSettingsSection(
                reviewModel: model, readiness: readiness, modelID: $formattingModelID,
                onServerChange: refreshModels, addKey: { openPane(.apiKeys) }
            )

            Section {
                if glossary.entries.isEmpty {
                    Text("Rien pour l'instant. Les noms propres que tu valides pendant la relecture s'ajoutent ici tout seuls.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(glossary.entries) { entry in
                        GlossaryRow(entry: entry) {
                            editor = GlossaryEditorRequest(entry: entry)
                        } onDelete: {
                            withAnimation(Theme.spring) { glossary.remove(entry.id) }
                        }
                    }
                }
                if let error = glossary.lastSaveError {
                    Label(String(localized: "Glossaire non enregistré : \(error)"), systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.red)
                }
            } header: {
                HStack {
                    Text("Glossaire")
                    Spacer()
                    Button {
                        editor = GlossaryEditorRequest(entry: nil)
                    } label: {
                        Label("Ajouter un terme", systemImage: "plus")
                            .labelStyle(.titleAndIcon)
                    }
                    .buttonStyle(.link)
                    .font(.callout)
                }
            } footer: {
                Text("Envoyé au moteur de transcription et au modèle de relecture pour bien écrire les noms.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .animation(Theme.spring, value: glossary.entries)
        .onChange(of: [modelID, formattingModelID], refreshModels)
        .sheet(item: $editor) { request in
            GlossaryEntryEditor(entry: request.entry) { term, misheard, note in
                withAnimation(Theme.spring) {
                    if var entry = request.entry {
                        entry.term = term
                        entry.misheard = misheard
                        entry.note = note
                        glossary.update(entry)
                    } else {
                        glossary.add(term: term, misheard: misheard, note: note, source: .manual)
                    }
                }
            }
        }
    }

    /// La relecture et la mise en forme réévaluent leur modèle et ce qui lui manque.
    private func refreshModels() {
        reviewer.keysRevision += 1
        formatter.keysRevision += 1
    }

    /// Modèles du menu, dans l'ordre du catalogue : un groupe par fournisseur en ligne, puis « Sur ton Mac ».
    static var modelGroups: [(title: String, models: [LLMModel])] {
        var groups: [(title: String, models: [LLMModel])] = []
        for model in LLMCatalog.models {
            let title = model.provider.requiresKey ? model.provider.displayName : String(localized: "Sur ton Mac")
            if let index = groups.firstIndex(where: { $0.title == title }) {
                groups[index].models.append(model)
            } else {
                groups.append((title, [model]))
            }
        }
        return groups
    }

    /// Nom du modèle dans le menu, avec ce qui lui manque.
    static func pickerLabel(_ model: LLMModel, readiness: LLMReadiness) -> String {
        switch readiness {
        case .ready: model.displayName
        case .missingKey: String(localized: "\(model.displayName) — Clé manquante")
        case .retired: String(localized: "\(model.displayName) — N'est plus proposé")
        default: String(localized: "\(model.displayName) — Indisponible")
        }
    }

    /// Le modèle choisi d'après l'identifiant enregistré, comme `ReviewSettings.selectedModel` : le défaut si rien
    /// n'est choisi, et un modèle qui n'est plus au catalogue tel quel (`isRetired`, jamais prêt) pour que
    /// l'utilisateur en choisisse un autre en connaissance de cause.
    static func selectedModel(id: String) -> LLMModel {
        let stored = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stored.isEmpty else { return LLMCatalog.model(id: LLMCatalog.defaultModelID)! }
        return LLMCatalog.model(id: stored) ?? ReviewSettings.retiredModel(id: stored)
    }

    /// Ce qui manque à chaque fournisseur (clé, Apple Intelligence).
    private var readinessByProvider: [APIProvider: LLMReadiness] {
        var result: [APIProvider: LLMReadiness] = [:]
        for model in LLMCatalog.models where result[model.provider] == nil {
            result[model.provider] = reviewer.readiness(of: model)
        }
        return result
    }
}

/// Les modèles du catalogue dans un menu, par groupe, avec ce qui manque à chacun. Un modèle choisi autrefois et
/// retiré depuis reste affiché.
private struct ModelOptions: View {
    let selected: LLMModel
    let readiness: [APIProvider: LLMReadiness]

    var body: some View {
        if selected.isRetired {
            Text(ReviewSettingsView.pickerLabel(selected, readiness: .retired))
                .tag(selected.id)
        }
        ForEach(ReviewSettingsView.modelGroups, id: \.title) { group in
            Section(group.title) {
                ForEach(group.models) { option in
                    Text(ReviewSettingsView.pickerLabel(option, readiness: readiness[option.provider] ?? .ready))
                        .tag(option.id)
                }
            }
        }
    }
}

/// Réglages de la mise en forme (vue Propre) : le modèle (celui de la relecture, ou un autre), les tics de langage,
/// et ce qui est retiré ou gardé.
struct FormattingSettingsSection: View {
    let reviewModel: LLMModel
    let readiness: [APIProvider: LLMReadiness]
    /// Identifiant du modèle choisi ; vide : comme la relecture.
    @Binding var modelID: String
    /// Appelé quand l'adresse ou le modèle du serveur local change.
    var onServerChange: () -> Void
    var addKey: () -> Void

    @AppStorage(FormattingSettings.removeLexicalTicsKey) private var removeLexicalTics = false

    var body: some View {
        let model = FormattingSettings.selectedModel(id: modelID, reviewModel: reviewModel)
        Section {
            Picker("Modèle", selection: $modelID) {
                Text("Comme la relecture")
                    .tag("")
                ModelOptions(selected: model, readiness: readiness)
            }
            // Comme la relecture : son état est déjà affiché plus haut.
            if !modelID.isEmpty {
                ModelStatusRow(model: model, readiness: model.isRetired ? .retired : readiness[model.provider] ?? .ready, addKey: addKey)
                if model.provider == .localServer, reviewModel.provider != .localServer {
                    LocalServerFields(onChange: onServerChange)
                }
            }
            Toggle(isOn: $removeLexicalTics) {
                Text("Retirer les tics de langage")
                Text("du coup, en fait, genre, tu vois…")
            }
            VStack(alignment: .leading, spacing: 6) {
                FormattingRuleLine(systemImage: "minus.circle", text: removeLexicalTics
                    ? String(localized: "Retirés : « euh », « hum » et les tics de langage.")
                    : String(localized: "Retirés : « euh », « hum » et les autres bruits d'hésitation."))
                FormattingRuleLine(systemImage: "ellipsis", text: String(localized: "Une hésitation suivie d'une vraie pause devient « … »."))
                FormattingRuleLine(systemImage: "checkmark.circle", text: String(localized: "Gardés : les « mmh » qui répondent et les interjections. Rien n'est reformulé."))
            }
            .padding(.vertical, 2)
        } header: {
            Text("Mise en forme")
        } footer: {
            Text("Ponctuation et paragraphes par \(model.displayName). Maintiens ⌥ dans la vue Propre pour voir les mots retirés.")
                .foregroundStyle(.secondary)
        }
    }
}

private struct FormattingRuleLine: View {
    let systemImage: String
    let text: String

    var body: some View {
        Label {
            Text(verbatim: text)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: systemImage)
                .foregroundStyle(.secondary)
                .frame(width: 16)
        }
        .font(.callout)
        .foregroundStyle(.secondary)
    }
}

/// Description du modèle choisi et, s'il n'est pas prêt, ce qu'il faut faire : ajouter la clé, ou la raison pour
/// laquelle Apple Intelligence est indisponible.
private struct ModelStatusRow: View {
    let model: LLMModel
    let readiness: LLMReadiness
    var addKey: () -> Void

    @Environment(\.openURL) private var openURL

    var body: some View {
        HStack(spacing: 6) {
            switch readiness {
            case .ready:
                Label(model.detail, systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.secondary)
                    .symbolRenderingMode(.hierarchical)
            case .missingKey(let provider):
                Label(String(localized: "Clé \(provider.displayName) manquante"), systemImage: "exclamationmark.circle.fill")
                    .foregroundStyle(.orange)
                Button("Ajouter la clé", action: addKey)
                    .buttonStyle(.link)
            default:
                Label(readiness.message ?? "", systemImage: "exclamationmark.circle.fill")
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                if readiness == .appleIntelligenceDisabled {
                    Button("Ouvrir Réglages Système") {
                        openURL(APIProvider.appleIntelligence.keyPageURL)
                    }
                    .buttonStyle(.link)
                }
            }
        }
        .font(.callout)
    }
}

private struct GlossaryRow: View {
    let entry: GlossaryEntry
    var onEdit: () -> Void
    var onDelete: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(verbatim: entry.term)
                        .fontWeight(.medium)
                    if entry.source == .review {
                        Image(systemName: "sparkles")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .help("Ajouté en acceptant une proposition de la relecture")
                    }
                }
                if !entry.misheard.isEmpty {
                    Text("Entendu : \(entry.misheard.joined(separator: ", "))")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                if let note = entry.note, !note.isEmpty {
                    Text(verbatim: note)
                        .font(.callout)
                        .foregroundStyle(.tertiary)
                }
            }
            Spacer(minLength: 8)
            Button(action: onEdit) {
                Image(systemName: "pencil")
            }
            .buttonStyle(.borderless)
            .help("Modifier")
            Button(role: .destructive, action: onDelete) {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .help("Supprimer")
        }
        .contextMenu {
            Button("Modifier…", action: onEdit)
            Button("Supprimer", role: .destructive, action: onDelete)
        }
    }
}

/// Ajout (`entry == nil`) ou modification d'un terme.
private struct GlossaryEditorRequest: Identifiable {
    let id = UUID()
    var entry: GlossaryEntry?
}

/// Feuille d'édition d'un terme du glossaire.
private struct GlossaryEntryEditor: View {
    let entry: GlossaryEntry?
    var onSave: (_ term: String, _ misheard: [String], _ note: String?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var term = ""
    @State private var misheard = ""
    @State private var note = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(entry == nil ? "Nouveau terme" : "Modifier le terme")
                .font(.headline)

            Form {
                TextField("Terme", text: $term, prompt: Text(verbatim: "ElevenLabs"))
                TextField("Mal entendu", text: $misheard, prompt: Text("élevant l'abs, 11 labs"))
                TextField("Note", text: $note, prompt: Text("Facultatif"))
            }
            .formStyle(.columns)

            Text("Sépare les formes mal entendues par des virgules.")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack {
                Spacer()
                Button("Annuler", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(String(localized: "action.save", defaultValue: "Enregistrer", comment: "Bouton : enregistrer (sauvegarder), pas « enregistrer un son »"), action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 400)
        .onAppear {
            term = entry?.term ?? ""
            misheard = entry?.misheard.joined(separator: ", ") ?? ""
            note = entry?.note ?? ""
        }
    }

    private func save() {
        let cleanTerm = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTerm.isEmpty else { return }
        let forms = misheard
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let cleanNote = note.trimmingCharacters(in: .whitespacesAndNewlines)
        onSave(cleanTerm, forms, cleanNote.isEmpty ? nil : cleanNote)
        dismiss()
    }
}
