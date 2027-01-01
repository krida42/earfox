import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Petite feuille d'export : format, version, options, aperçu, puis « Copier » ou « Enregistrer… ».
struct ExportSheet: View {
    @Bindable var model: ExportSheetModel
    /// Après une copie ou un enregistrement réussi : message passager.
    var onDone: (Toast) -> Void = { _ in }

    @Environment(\.dismiss) private var dismiss
    @State private var saveError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, 20)
                .padding(.top, 18)
                .padding(.bottom, 4)

            Form {
                Section {
                    Picker("Format", selection: $model.format) {
                        ForEach(ExportFormat.allCases, id: \.self) { format in
                            Label(format.menuTitle, systemImage: format.systemImage)
                                .tag(format)
                        }
                    }
                    if model.showsVersionPicker {
                        Picker("Version", selection: $model.version) {
                            ForEach(model.versions, id: \.self) { version in
                                Text(version.title).tag(version)
                            }
                        }
                        .pickerStyle(.segmented)
                        if model.isCleanWithoutFormatting {
                            Text("Pas encore mis en forme : les « euh » sont retirés, sans la ponctuation du modèle.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    } else {
                        LabeledContent("Version") {
                            Text(model.version.title)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if model.showsTimestampsOption {
                        Toggle("Horodatages", isOn: $model.includeTimestamps)
                    }
                    if model.showsSpeakerNamesOption {
                        Toggle("Noms des speakers", isOn: $model.speakerNamesInSubtitles)
                    }
                }

                Section {
                    ScrollView {
                        Text(verbatim: model.preview)
                            .font(.system(.callout, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineSpacing(2)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                            .padding(.vertical, 2)
                    }
                    .frame(height: 170)
                    .scrollBounceBehavior(.basedOnSize)
                    .overlay(alignment: .topTrailing) {
                        // Une longue transcription prend un moment : l'indicateur n'apparaît que si ça dure.
                        if model.isComputing { DelayedProgress() }
                    }
                } header: {
                    Text("Aperçu")
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .fixedSize(horizontal: false, vertical: true)
            .animation(Theme.spring, value: model.format)

            if let message = saveError ?? model.errorMessage {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 8)
            }

            footer
                .padding(.horizontal, 20)
                .padding(.bottom, 18)
        }
        .frame(width: 520)
    }

    private var header: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle().fill(.tint.opacity(0.14))
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.tint)
                    .offset(y: -1)
            }
            .frame(width: 36, height: 36)
            VStack(alignment: .leading, spacing: 1) {
                Text("Exporter")
                    .font(.headline)
                Text(verbatim: model.source.recording.title)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if let file = model.file {
                Text(verbatim: file.fileName)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 12)
            Button("Annuler", role: .cancel) { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button {
                if model.copy() {
                    onDone(Toast(message: String(localized: "Copié dans le presse-papiers"), systemImage: "doc.on.doc"))
                    dismiss()
                }
            } label: {
                Text("Copier")
            }
            .disabled(!model.canExport)
            Button("Enregistrer…", action: save)
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!model.canExport)
        }
    }

    /// Panneau d'enregistrement avec le nom proposé, puis écriture du fichier.
    private func save() {
        guard let file = model.file else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = file.fileName
        panel.allowedContentTypes = [file.contentType]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        let write: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try file.data.write(to: url, options: .atomic)
                saveError = nil
                onDone(Toast(message: String(localized: "Exporté : \(url.lastPathComponent)"), systemImage: "checkmark.circle"))
                dismiss()
            } catch {
                saveError = String(localized: "Impossible d'enregistrer le fichier : \(error.localizedDescription)")
            }
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: write)
        } else {
            write(panel.runModal())
        }
    }
}

/// Petit indicateur de calcul qui n'apparaît qu'après un court délai, pour éviter un flash quand c'est rapide.
private struct DelayedProgress: View {
    @State private var isVisible = false

    var body: some View {
        ProgressView()
            .controlSize(.small)
            .opacity(isVisible ? 1 : 0)
            .task {
                try? await Task.sleep(for: .milliseconds(250))
                withAnimation(.easeIn(duration: 0.2)) { isVisible = true }
            }
    }
}
