import AskKeyBroker

struct FrozenApprovalMaterial: Sendable {
    let title: String
    let content: String
    let encoding: String

    static func revealPresentation(for kind: BrokerCatalogPayloadKind) -> ManagementAuthenticationPresentation {
        let action: ManagementAuthenticationAction = switch kind {
        case .text: .reveal
        case .file: .revealFrozenFile
        }
        return .current(reason: action.reasonKey)
    }
}
