import AskKeyBroker
import AskKeyVault
import Foundation

/// The two sides as the Vault gives them (`SyncDecisionSides`).
struct SyncSides: Equatable {
    /// Nil for a deletion, and so is `other`.
    let thisMac: ManagedTextCredential?
    let other: ManagedTextCredential?
    let differences: Set<SyncDifference>
}

/// The two sides of a conflict or of a held change, field by field (credential-sync spec → Mac App and copy). Without the
/// revealed sides it holds no content, no file name and no private note.
struct SyncComparison: Equatable {
    struct Line: Equatable {
        let label: String
        /// One for each column.
        let cells: [Cell]
    }

    struct Cell: Equatable {
        var texts: [Text] = []
    }

    struct Text: Equatable {
        let text: String
        /// Contents are set in the monospaced font.
        var isContent = false

        static let concealed = Text(text: "••••••••", isContent: true)
    }

    /// The Mac that each column shows. A side stands alone if the other one is a deletion or is the same.
    let columns: [String]
    let lines: [Line]
    /// Whether **Authenticate and Reveal** shows more than this, or already does.
    var hasSecrets: Bool { isRevealed || lines.contains { $0.cells.contains { $0.texts.contains(.concealed) } } }
    let isRevealed: Bool

    init(_ sides: SyncSides, macName: String?, revealed: SyncSides? = nil) {
        let shown = revealed ?? sides
        let both = [(appLocalized("This Mac"), shown.thisMac), (SyncDecisionText.mac(macName), shown.other)]
        let isCompared = shown.thisMac != nil && shown.other != nil && !sides.differences.isEmpty
        // Two equal sides show as the other Mac's.
        let columns = isCompared ? both : both.last { $0.1 != nil }.map { [$0] } ?? []
        let parts = columns.compactMap(\.1)
        let fields = Field.all(parts).filter { !isCompared || $0.differs(sides.differences, between: parts) }
        self.columns = columns.map(\.0)
        lines = fields.map { field in
            Line(label: field.label, cells: parts.indices.map { index in
                field.cell(of: parts[index], beside: isCompared ? parts[1 - index] : nil, sides.differences,
                           isRevealed: revealed != nil)
            })
        }
        isRevealed = revealed != nil
    }

    /// Below a held change stands which fields it changes. If one side is a deletion, that is the whole credential, and
    /// nothing is listed.
    static func changedFields(_ sides: SyncSides) -> [String] {
        guard let thisMac = sides.thisMac, let other = sides.other else { return [] }
        return Field.all([thisMac, other]).filter { $0.differs(sides.differences, between: [thisMac, other]) }.map(\.label)
    }
}

/// A line of the table, in its order.
private enum Field: Hashable {
    case name, group, permission, expiry, instructions, privateNotes, recycled
    /// The one content of a credential without components.
    case value, file
    case component(String)

    static func all(_ sides: [ManagedTextCredential]) -> [Field] {
        var components: [Field] = []
        for field in sides.flatMap(contents) where !components.contains(field) { components.append(field) }
        // Only a side that is in the Recycle Bin says so.
        let isRecycled = sides.contains { $0.deletedAt != nil }
        return [.name, .group, .permission, .expiry, .instructions, .privateNotes] + (isRecycled ? [.recycled] : []) + components
    }

    private static func contents(_ side: ManagedTextCredential) -> [Field] {
        switch side.payloadKind {
        case .text: [.value]
        case .file: [.file]
        case .bundle: side.components.map { .component($0.name) }
        }
    }

    var label: String {
        switch self {
        case .name: appLocalized("Name")
        case .group: appLocalized("Group")
        case .permission: appLocalized("Agent Permission")
        case .expiry: appLocalized("Expires")
        case .instructions: appLocalized("Instructions for Agent")
        case .privateNotes: appLocalized("Private notes")
        case .recycled: appLocalized("Recycle Bin")
        case .value: appLocalized("Value")
        case .file: appLocalized("File")
        case .component(let name): CredentialTemplate.fieldTitle(for: name)
        }
    }

    /// What the read said about this field's content and mapping. One that only one side has differs whole.
    private func part(_ differences: Set<SyncDifference>, isOnBoth: Bool) -> (mapping: Bool, content: Bool) {
        guard isOnBoth else { return (true, true) }
        let name: String? = if case .component(let name) = self { name } else { nil }
        return (differences.contains(.mapping(component: name)), differences.contains(.content(component: name)))
    }

    func differs(_ differences: Set<SyncDifference>, between sides: [ManagedTextCredential]) -> Bool {
        switch self {
        case .name: differences.contains(.name)
        case .group: differences.contains(.group)
        case .permission: differences.contains(.permission)
        case .expiry: differences.contains(.expiry)
        case .instructions: differences.contains(.usageInstructions)
        case .privateNotes: differences.contains(.privateNotes)
        case .recycled: differences.contains(.isRecycled)
        case .value, .file, .component:
            !sides.allSatisfy { content(of: $0) != nil } || part(differences, isOnBoth: true) != (false, false)
        }
    }

    func cell(of side: ManagedTextCredential, beside other: ManagedTextCredential?, _ differences: Set<SyncDifference>,
              isRevealed: Bool) -> SyncComparison.Cell {
        if self == .privateNotes, !isRevealed { return .init(texts: [.concealed]) }
        let text: String? = switch self {
        case .name: side.name
        case .group: side.groupName
        case .permission: side.permission.editorTitle
        case .expiry: side.expiresAt.map(FrozenEditorMoreSettingsPresentation.expiryText)
        case .instructions: side.usageInstructions
        case .privateNotes: side.privateNotes
        case .recycled: side.deletedAt.map { DevicesPresentation.date($0, time: false) }
        case .value, .file, .component: nil
        }
        if let text { return .init(texts: text.isEmpty ? [] : [.init(text: text)]) }
        guard let content = content(of: side) else { return .init() }
        let opposite = other.flatMap(self.content)
        let shows = other == nil ? (mapping: true, content: true) : part(differences, isOnBoth: opposite != nil)
        var texts: [SyncComparison.Text] = []
        if shows.content {
            if !isRevealed {
                texts.append(.concealed)
            } else if let opposite, opposite.value == content.value {
                texts.append(.init(text: appLocalizedFormat("Masking: %@", ApprovalCopy.masking(content.isMasked))))
            } else {
                texts.append(.init(text: content.text, isContent: true))
            }
        }
        if shows.mapping { texts.append(.init(text: ApprovalCopy.deliveryTarget(content.delivery).plainText)) }
        return .init(texts: texts)
    }

    private struct Content {
        let value: CredentialComponentValue?
        let delivery: CredentialComponentDelivery
        let isMasked: Bool

        var text: String {
            switch value {
            case .text(let text): text
            case .file(let name, let bytes):
                "\(name) · \(ByteCountFormatter.string(fromByteCount: Int64(bytes.count), countStyle: .file))"
            case nil: appLocalized("Unavailable")
            }
        }
    }

    private func content(of side: ManagedTextCredential) -> Content? {
        switch self {
        case .value where side.payloadKind == .text:
            Content(value: side.value.map { .text($0) },
                    delivery: side.environmentVariable.map { .environmentVariable($0) } ?? .none, isMasked: true)
        case .file where side.payloadKind == .file:
            Content(value: side.fileBytes.map { .file(filename: side.originalFilename ?? "", bytes: $0) },
                    delivery: side.environmentVariable.map { .temporaryFile($0) } ?? .none, isMasked: true)
        case .component(let name) where side.payloadKind == .bundle:
            side.components.first { $0.name == name }.map { Content(value: $0.value, delivery: $0.delivery, isMasked: $0.masked) }
        default: nil
        }
    }
}
