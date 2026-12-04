import Foundation
import AskKeyBroker

/// Presentation only: the frozen summary remains the approval's source of truth.
struct FrozenWriteSummaryContent: Equatable {
    struct Change<Value: Equatable>: Equatable {
        let before: Value
        let after: Value
    }

    struct Component: Equatable {
        let name: String
        /// Set on modify only: how this item changes.
        let tag: ApprovalTag?
        let delivery: BrokerComponentDelivery
        /// Its value is new, so it can be viewed before approving.
        let carriesValue: Bool
        /// Modify: where the value goes, when that changes.
        var deliveryChange: Change<BrokerComponentDelivery>? = nil
        /// Modify: whether the value is masked, when both states are known
        /// and differ.
        var maskChange: Change<Bool>? = nil
        /// Modify: the masking an upsert sets when the stored one is unknown
        /// or absent. Only an unmasked result is listed, and it is not
        /// counted as a change.
        var resultingMasking: Bool? = nil

        var changesSettings: Bool { deliveryChange != nil || maskChange != nil }
    }

    /// A standalone file write: the uploaded file the approval is bound to.
    struct FileUpload: Equatable {
        let filename: String
        let byteCount: Int
    }

    struct GroupChange: Equatable {
        let before: String
        let after: String
        let createsGroup: Bool
    }

    let operation: BrokerApprovalOperation
    /// The line under the card's title: where a new credential goes, or what
    /// a change does. Delete says the same for every card, so it has none here.
    let subtitle: String?
    let components: [Component]
    /// Create: the instructions to save; empty when there are none.
    let instructions: String
    /// Modify: the word-level change, when the instructions change.
    let instructionsDiff: ApprovalTextDiff?
    /// Modify: the group before and after, when it changes.
    let groupChange: GroupChange?
    let valueOnlyChange: Bool
    /// A modify that overwrites or removes values that can't be recovered.
    let isDestructive: Bool
    /// Standalone file writes only; their summary has no items.
    let file: FileUpload?

    var valueComponents: [Component] { components.filter(\.carriesValue) }
    /// Modify: the items that change, in order; unchanged ones are left out.
    var changedComponents: [Component] { components.filter { $0.tag != nil && $0.tag != .unchanged } }

    init(summary: BrokerCredentialWriteSummary, requester: String) {
        operation = summary.operation
        file = nil
        let modify = summary.operation == .modify
        let components = modify
            ? Self.modifiedComponents(summary)
            : (summary.operation == .delete ? summary.before : summary.after).map {
                Component(name: ApprovalCopy.escapedName($0.name), tag: nil, delivery: $0.delivery, carriesValue: summary.operation == .create)
            }
        self.components = components
        let beforeInstructions = summary.beforeUsageInstructions ?? ""
        let afterInstructions = summary.afterUsageInstructions ?? ""
        let instructionsChanged = beforeInstructions != afterInstructions
        let groupChanged = summary.beforeGroup != summary.afterGroup
        instructions = summary.operation == .create ? ApprovalCopy.instructions(afterInstructions) : ""
        instructionsDiff = modify && instructionsChanged
            ? ApprovalTextDiff(before: ApprovalCopy.instructions(beforeInstructions),
                               after: ApprovalCopy.instructions(afterInstructions)) : nil
        groupChange = modify && groupChanged
            ? GroupChange(before: ApprovalCopy.group(summary.beforeGroup), after: ApprovalCopy.group(summary.afterGroup),
                          createsGroup: summary.createsGroup)
            : nil
        let componentsChanged = modify && components.contains { $0.tag != .unchanged }
        valueOnlyChange = componentsChanged && !instructionsChanged && !groupChanged
            && components.allSatisfy { $0.tag == .unchanged || ($0.tag == .replaced && !$0.changesSettings) }
        isDestructive = modify && components.contains { $0.tag == .replaced || $0.tag == .removed }
        switch summary.operation {
        case .create:
            subtitle = summary.afterGroup.map { group in
                summary.createsGroup
                    ? appLocalizedFormat("In the new group %@", ApprovalCopy.quoted(group))
                    : appLocalizedFormat("In the group %@", ApprovalCopy.quoted(group))
            }
        case .modify where valueOnlyChange:
            subtitle = components.filter { $0.tag == .replaced }.count == 1
                ? appLocalized("Approval old value loss")
                : appLocalized("Approval old values loss")
        case .modify:
            let changes = Self.changeSubtitle(components, instructions: instructionsChanged, group: groupChanged)
            subtitle = Self.withConsequences(changes, components: components)
        case .read, .delete, .organize:
            subtitle = nil
        }
    }

    /// A file credential created from, or replaced by, one uploaded file.
    init(file summary: BrokerFileWriteSummary) {
        operation = summary.operation
        let replaces = summary.operation == .modify
        file = FileUpload(filename: ApprovalCopy.declared(summary.originalFilename, cap: Self.filenameByteCap) ?? "",
                          byteCount: summary.byteCount)
        subtitle = replaces ? appLocalized("Approval old value loss") : nil
        components = []
        instructions = ""
        instructionsDiff = nil
        groupChange = nil
        valueOnlyChange = replaces
        isDestructive = replaces
    }

    private static let filenameByteCap = 255

    /// Frozen upserts replace values even when the old value is unknown.
    /// Value, delivery and masking are compared separately. Stored masking
    /// is not read before approval (it lives with the values), so when it is
    /// unknown only an unmasked result is listed, never a before → after.
    private static func modifiedComponents(_ summary: BrokerCredentialWriteSummary) -> [Component] {
        let digestsEqual = summary.beforeDigest != nil && summary.beforeDigest == summary.afterDigest
        let before = Dictionary(summary.before.map { (ApprovalCopy.matchKey($0.name), $0) }, uniquingKeysWith: { first, _ in first })
        let afterNames = Set(summary.after.map { ApprovalCopy.matchKey($0.name) })
        var rows = summary.after.map { after -> Component in
            guard let old = before[ApprovalCopy.matchKey(after.name)] else {
                return Component(name: ApprovalCopy.escapedName(after.name), tag: .new, delivery: after.delivery, carriesValue: true,
                                 resultingMasking: after.masked == false ? false : nil)
            }
            let valueChanged: Bool
            if let changed = after.valueChanged {
                valueChanged = changed
            } else if let oldDigest = old.valueDigest, let newDigest = after.valueDigest {
                valueChanged = oldDigest != newDigest
            } else {
                // Without per-item digests, claim a replacement unless nothing changed.
                valueChanged = old.byteCount != after.byteCount || old.payloadKind != after.payloadKind || !digestsEqual
            }
            let deliveryChange = old.delivery != after.delivery ? Change(before: old.delivery, after: after.delivery) : nil
            var maskChange: Change<Bool>?
            var resultingMasking: Bool?
            if let maskedBefore = old.masked, let maskedAfter = after.masked {
                maskChange = maskedBefore != maskedAfter ? Change(before: maskedBefore, after: maskedAfter) : nil
            } else if old.masked == nil, after.masked == false {
                resultingMasking = false
            }
            let tag: ApprovalTag
            if valueChanged {
                tag = .replaced
            } else {
                tag = deliveryChange != nil || maskChange != nil || old.name != after.name ? .changed : .unchanged
            }
            return Component(name: ApprovalCopy.escapedName(after.name), tag: tag, delivery: after.delivery, carriesValue: valueChanged,
                             deliveryChange: deliveryChange, maskChange: maskChange, resultingMasking: resultingMasking)
        }
        rows += summary.before.filter { !afterNames.contains(ApprovalCopy.matchKey($0.name)) }.map {
            Component(name: ApprovalCopy.escapedName($0.name), tag: .removed, delivery: $0.delivery, carriesValue: false)
        }
        return rows
    }

    /// Changes first; value loss always ends the subtitle.
    private static func changeSubtitle(_ components: [Component], instructions: Bool,
                                       group: Bool) -> String {
        func count(_ tag: ApprovalTag) -> Int { components.filter { $0.tag == tag }.count }
        let replaced = count(.replaced), added = count(.new), removed = count(.removed)
        let delivery = components.filter { $0.deliveryChange != nil }.count
        let masking = components.filter { $0.maskChange != nil }.count
        // Any other setting, such as an item's spelling.
        let changed = components.filter { $0.tag == .changed && !$0.changesSettings }.count
        var clauses: [String] = []
        if replaced > 0 {
            clauses.append(replaced == 1 ? appLocalized("replaces 1 value") : appLocalizedFormat("replaces %lld values", replaced))
        }
        if delivery > 0 {
            clauses.append(delivery == 1
                ? appLocalized("changes the delivery of 1 item") : appLocalizedFormat("changes the delivery of %lld items", delivery))
        }
        if masking > 0 {
            clauses.append(masking == 1
                ? appLocalized("changes the masking of 1 item") : appLocalizedFormat("changes the masking of %lld items", masking))
        }
        if changed > 0 {
            clauses.append(changed == 1
                ? appLocalized("changes the settings of 1 item") : appLocalizedFormat("changes the settings of %lld items", changed))
        }
        var changes: [String] = []
        if instructions { changes.append(appLocalized("the instructions")) }
        if group { changes.append(appLocalized("the group")) }
        if !changes.isEmpty {
            clauses.append(appLocalizedFormat("changes %@", ApprovalCopy.list(changes)))
        }
        if added > 0 {
            clauses.append(added == 1 ? appLocalized("adds 1 item") : appLocalizedFormat("adds %lld items", added))
        }
        if removed > 0 {
            clauses.append(removed == 1 ? appLocalized("removes 1 item") : appLocalizedFormat("removes %lld items", removed))
        }
        guard !clauses.isEmpty else { return appLocalized("Nothing changes") }
        return ApprovalCopy.capitalized(clauses.joined(separator: appLocalized("Clause separator")))
    }

    private static func withConsequences(_ changes: String, components: [Component]) -> String {
        let replaced = components.filter { $0.tag == .replaced }.count
        let removed = components.filter { $0.tag == .removed }.count
        switch (replaced, removed) {
        case (0, 0): return changes
        case (1, 0): return appLocalizedFormat("Approval old value loss summary", changes)
        case (_, 0): return appLocalizedFormat("Approval old values loss summary", changes)
        case (0, 1): return appLocalizedFormat("Approval removed value loss summary", changes)
        case (0, _): return appLocalizedFormat("Approval removed values loss summary", changes)
        default: return appLocalizedFormat("Approval old and removed values loss summary", changes)
        }
    }
}
