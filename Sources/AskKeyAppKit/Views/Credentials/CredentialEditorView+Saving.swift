import AppKit
import SwiftUI
import AskKeyBroker
import AskKeyVault

extension CredentialEditorView {
    func save() {
        if let credential, !didLoadSecrets {
            if vault.updateCredentialMetadata(
                id: credential.id,
                expectedTag: loadedRowTag,
                name: name,
                usageInstructions: usageInstructions,
                groupName: groupName,
                permission: permission,
                expiresAt: parsedExpiryDate
            ) {
                close()
            }
            return
        }
        if credential == nil || payloadKind == .bundle {
            guard let input = bundleInput() else {
                vault.errorMessage = appLocalized("Complete every credential component before saving.")
                return
            }
            if let existingImportCredential {
                switch importSelection.decision(previewing: existingImportCredential) {
                case .skip:
                    close()
                case .replace(let target):
                    Task {
                        if await vault.replaceImportedBundleCredential(
                            id: target.id,
                            expectedTag: target.rowTag,
                            components: input.components
                        ) {
                            close()
                        }
                    }
                case .decideAgain:
                    break
                }
                return
            }
            if let credential {
                guard vault.updateBundleCredential(id: credential.id, expectedTag: loadedRowTag, input) else { return }
            } else {
                guard vault.addBundleCredential(input) else { return }
            }
        } else if payloadKind == .file {
            let input = FileCredentialInput(
                name: name,
                snapshot: snapshot,
                usageInstructions: usageInstructions,
                privateNotes: privateNotes,
                groupName: groupName,
                environmentVariable: environmentVariable.isEmpty ? nil : environmentVariable,
                permission: permission,
                expiresAt: parsedExpiryDate
            )
            if let credential {
                vault.updateFileCredential(id: credential.id, expectedTag: loadedRowTag, input)
            } else {
                vault.addFileCredential(input)
            }
        } else {
            let input = TextCredentialInput(
                name: name,
                value: value,
                usageInstructions: usageInstructions,
                privateNotes: privateNotes,
                groupName: groupName,
                environmentVariable: environmentVariable.isEmpty ? nil : environmentVariable,
                permission: permission,
                expiresAt: parsedExpiryDate
            )
            if let credential {
                vault.updateTextCredential(id: credential.id, expectedTag: loadedRowTag, input)
            } else {
                vault.addTextCredential(input)
            }
        }
        close()
    }

    func close() {
        if let onClose { onClose() } else { dismiss() }
    }

    private func bundleInput() -> BundleCredentialInput? {
        guard let savedComponents = CredentialEditorComponentValidation.inputs(components) else {
            return nil
        }
        return BundleCredentialInput(
            name: name,
            components: savedComponents,
            usageInstructions: usageInstructions,
            privateNotes: privateNotes,
            groupName: groupName,
            permission: permission,
            expiresAt: parsedExpiryDate
        )
    }

    var parsedExpiryDate: Date? {
        FrozenEditorMoreSettingsPresentation.expiryDate(from: expiryDateText)
    }

    /// What replacing `existing` with the imported items keeps and changes.
    func replacementPresentation(_ existing: ManagedTextCredential) -> FrozenImportReplacementPresentation {
        FrozenImportReplacementPresentation(
            existing: existing,
            imported: CredentialEditorComponentValidation.inputs(components)
        )
    }

    /// After an `.env` import into `credential`, every difference saving makes
    /// to its stored items.
    func editImportPresentation(_ credential: ManagedTextCredential) -> FrozenImportReplacementPresentation? {
        guard isEnvImport, didLoadSecrets,
              let inputs = CredentialEditorComponentValidation.inputs(components) else { return nil }
        return FrozenImportReplacementPresentation(
            permission: permission,
            expiresAt: nil,
            changes: CredentialImportReplacement.difference(
                inputs, from: CredentialImportReplacement.existingComponents(of: credential))
        )
    }

    static var importedName: String { appLocalized("Imported environment variables") }

    /// Imported pairs as drafts; items already in `existing` keep their
    /// delivery and masking by name, as a replacement does. New keys that
    /// would change how a process starts are kept in the App.
    static func importedDrafts(
        _ pairs: [(name: String, value: String)],
        keeping existing: [CredentialComponentDraft] = []
    ) -> [CredentialComponentDraft] {
        let current = existing.compactMap { draft -> ManagedCredentialComponent? in
            let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return nil }
            let delivery = draft.delivery ?? (draft.kind == .file ? .temporaryFile(name) : .environmentVariable(name))
            return ManagedCredentialComponent(name: name, kind: draft.kind, value: nil, delivery: delivery, masked: draft.masked)
        }
        let imported = FrozenFileImportMapping.components(fromEnv: pairs)
        return zip(pairs, CredentialImportReplacement.components(imported, replacing: current)).map { pair, merged in
            var draft = CredentialComponentDraft(name: pair.name, text: pair.value)
            // A default mapping stays implicit so it follows a renamed key.
            draft.delivery = merged.delivery == .environmentVariable(pair.name) ? nil : merged.delivery
            draft.masked = merged.masked
            return draft
        }
    }

    var existingImportCredential: ManagedTextCredential? {
        guard credential == nil, isEnvImport else { return nil }
        let candidate = normalizedCredentialName(name)
        return vault.credentials.first {
            normalizedCredentialName($0.name) == candidate
        }
    }

    private func normalizedCredentialName(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCanonicalMapping
            .folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .precomposedStringWithCanonicalMapping
    }
}
