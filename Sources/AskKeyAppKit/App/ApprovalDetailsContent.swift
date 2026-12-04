import AppKit
import AskKeyBroker

/// Label/value rows in a fixed order. Changed items carry their consequence
/// inline; Details adds no duplicate title or subtitle row.
struct ApprovalDetailsContent: Equatable {
    struct Line: Equatable {
        var tag: ApprovalTag? = nil
        let text: ApprovalLine
        /// A second line in the secondary color, such as a step's result.
        var note: String? = nil
        var wrapsVariables: Bool = false
        /// Lines under the first one that belong to it, such as an item's
        /// delivery before and after.
        var changes: [ApprovalLine] = []
    }

    enum Value: Equatable {
        case text(String)
        case code(String)
        case lines([Line])
        /// Full before/after text with removed words struck through and
        /// additions underlined.
        case diff(ApprovalTextDiff)
        /// New values, masked until viewed with another authentication.
        case revealableValue
    }

    struct Row: Equatable {
        let label: String
        let value: Value
        var note: ApprovalLine? = nil
    }

    let rows: [Row]

    init(request: BrokerApprovalOperationRequest, credentialName: String, write: FrozenWriteSummaryContent? = nil,
         organization: FrozenOrganizationSummaryContent? = nil, timedAllowanceEnabled: Bool = false,
         timedAllowanceMinutes: Int = 30, groupSnapshot: BrokerGroupAllowanceSnapshot? = nil,
         remote: RemoteApprovalStatus? = nil, now: Date = Date()) {
        var rows = [Row(label: appLocalized("Requested by"),
                        value: .text(appLocalizedFormat("%@ (not verified)", ApprovalCopy.requester(request))))]
        if let purpose = ApprovalCopy.purpose(request) {
            rows.append(Row(label: appLocalized("Purpose"), value: .text(appLocalizedFormat("%@ (not verified)", purpose))))
        }
        switch request.operation {
        case .read:
            if let display = request.display {
                rows.append(Row(label: appLocalized("Command"), value: .code(display.commandLine)))
                if let directory = display.workingDirectory, !directory.isEmpty {
                    rows.append(Row(label: appLocalized("Runs in"), value: .code(directory)))
                }
                rows.append(Row(label: appLocalized("Hands over"),
                                value: .lines(Self.handsOver(display, credentialName: credentialName))))
            }
            if timedAllowanceEnabled {
                rows.append(Row(label: appLocalizedFormat("%lld minutes", timedAllowanceMinutes),
                                value: .text(FrozenApprovalActions.timedScope(minutes: timedAllowanceMinutes))))
                if let snapshot = groupSnapshot {
                    rows.append(Row(label: appLocalized("Group"), value: .text(ApprovalCopy.escapedName(snapshot.groupName))))
                    rows.append(Row(label: appLocalized("Entire group"), value: .lines(snapshot.members.map {
                        Line(text: ApprovalLine(ApprovalCopy.escapedName($0.name)))
                    }), note: ApprovalLine(FrozenApprovalActions.groupTimedScope(minutes: timedAllowanceMinutes))))
                    if let expiry = snapshot.earliestExpiry,
                       expiry < now.addingTimeInterval(TimeInterval(timedAllowanceMinutes) * 60) {
                        rows.append(Row(label: appLocalized("Expires"), value: .text(appLocalizedFormat(
                            "The whole allowance ends after %1$lld minutes or at %2$@, whichever comes first, because a listed credential expires then.",
                            timedAllowanceMinutes, expiry.formatted(.dateTime.locale(AppLanguage.locale(for: AppLanguage.current)))))))
                    }
                }
            }
            if let remote, !remote.approvers.isEmpty {
                rows.append(Row(label: appLocalized("iPhone"), value: .lines(remote.approvers.map(Self.remoteLine))))
            }
        case .create, .modify, .delete:
            if let write {
                rows += Self.writeRows(write, requester: ApprovalCopy.requester(request))
            } else if request.operation != .delete {
                rows.append(Row(label: appLocalized("Value"), value: .revealableValue))
            }
        case .organize:
            rows += (organization?.rows ?? []).map { step in
                Row(label: step.lastNumber.map { appLocalizedFormat("Steps %1$lld–%2$lld", step.number, $0) }
                        ?? appLocalizedFormat("Step %lld", step.number),
                    value: .lines([Line(tag: step.tag, text: ApprovalLine(step.title), note: step.detail)]))
            }
        }
        self.rows = rows
    }

    /// One line per variable the command gets. A credential with a variable
    /// has one item, named after the credential. Bundle mappings arrive from
    /// separately encrypted metadata, without opening component values.
    private static func handsOver(_ display: BrokerApprovalOperationRequest.Display, credentialName: String) -> [Line] {
        guard let environment = display.environmentVariables, let files = display.temporaryFileVariables else {
            return [Line(text: ApprovalLine(appLocalized("The delivery mapping is unavailable. This run will be refused. Choose Deny.")))]
        }
        let lines: [Line]
        if let components = display.components {
            lines = components.compactMap { component in
                switch component.delivery {
                case .environmentVariable(let variable): return deliveredLine(component.name, variable: variable, file: false)
                case .temporaryFile(let variable): return deliveredLine(component.name, variable: variable, file: true)
                case .none: return nil
                }
            }
        } else {
            lines = environment.map { deliveredLine(credentialName, variable: $0, file: false) }
                + files.map { deliveredLine(credentialName, variable: $0, file: true) }
        }
        return lines.isEmpty ? [Line(text: ApprovalLine(appLocalized("Nothing from this credential is given to the command")))] : lines
    }

    /// Where a read request went (ADR 0014 → Mac App): sending, sent but not
    /// delivered, or delivered, on the Mac's clock.
    private static func remoteLine(_ approver: RemoteApprovalStatus.Approver) -> Line {
        if let delivered = approver.deliveredAt {
            return Line(text: ApprovalLine(appLocalizedFormat("Delivered to “%1$@” at %2$@", approver.displayName,
                                                              remoteTime(delivered))))
        }
        guard let sent = approver.sentAt else {
            return Line(text: ApprovalLine(appLocalizedFormat("Sending to “%@”…", approver.displayName)))
        }
        return Line(text: ApprovalLine(appLocalizedFormat("Sent to “%1$@” at %2$@", approver.displayName, remoteTime(sent))),
                    note: appLocalized("Not delivered yet"))
    }

    static func remoteTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = AppLanguage.locale(for: AppLanguage.current)
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    private static func deliveredLine(_ name: String, variable: String, file: Bool) -> Line {
        let format = file ? appLocalized("%1$@ → temporary file %2$@") : appLocalized("%1$@ → environment variable %2$@")
        return Line(text: ApprovalLine(format: format, plain: [ApprovalCopy.escapedName(name)], code: [variable]), wrapsVariables: true)
    }

    private static func writeRows(_ write: FrozenWriteSummaryContent, requester: String) -> [Row] {
        if let file = write.file {
            return [Row(label: appLocalized("File"), value: .text(file.filename + " · " + String(file.byteCount) + " B")),
                    Row(label: appLocalized("Value"), value: .revealableValue)]
        }
        var rows: [Row] = []
        switch write.operation {
        case .create:
            rows.append(Row(label: appLocalized("Contents"), value: .lines(write.components.map { component in
                Line(text: ApprovalLine(format: "%@", code: [component.name]) + ApprovalLine(" · ")
                    + ApprovalCopy.delivery(component.delivery))
            })))
            if !write.instructions.isEmpty {
                rows.append(Row(label: appLocalized("Instructions"), value: .text(write.instructions)))
            }
        case .modify:
            let changed = write.changedComponents
            if !changed.isEmpty {
                rows.append(Row(label: appLocalized("Changes"), value: .lines(changed.map(changeLine))))
            }
            if let diff = write.instructionsDiff {
                rows.append(Row(label: appLocalized("Instructions"), value: .diff(diff)))
            }
            if let group = write.groupChange {
                let after = group.createsGroup ? appLocalizedFormat("%@ (new group)", group.after) : group.after
                rows.append(Row(label: appLocalized("Group"), value: .text(group.before + " → " + after)))
            }
        case .delete:
            rows.append(Row(label: appLocalized("Contents"), value: .lines(write.components.map {
                Line(text: ApprovalLine(format: "%@", code: [$0.name]))
            })))
        case .read, .organize:
            break
        }
        if !write.valueComponents.isEmpty {
            let names = ApprovalLine.codeList(write.valueComponents.map(\.name))
            let replacement = write.valueComponents.contains { $0.tag == .replaced }
            let format = write.valueComponents.count == 1
                ? (replacement ? "%1$@ knows the new %2$@ value." : "%1$@ knows the value of %2$@.")
                : (replacement ? "%1$@ knows the new values of %2$@." : "%1$@ knows the values of %2$@.")
            rows.append(Row(label: appLocalized("Value"), value: .revealableValue,
                note: ApprovalLine(format: appLocalized(format), arguments: [ApprovalLine(requester), names])))
        }
        return rows
    }

    /// One changed item with its consequence. A new item says where its value
    /// goes; a changed delivery or masking follows as before → after.
    private static func changeLine(_ component: FrozenWriteSummaryContent.Component) -> Line {
        let consequence = switch component.tag {
        case .replaced: appLocalized(" (old value can’t be recovered)")
        case .removed: appLocalized(" (can’t be recovered)")
        default: ""
        }
        var text = ApprovalLine(format: "%@", code: [component.name]) + ApprovalLine(consequence)
        if component.tag == .new { text = text + ApprovalLine(" · ") + ApprovalCopy.delivery(component.delivery) }
        var changes: [ApprovalLine] = []
        if let delivery = component.deliveryChange {
            changes.append(ApprovalLine(format: appLocalized("Delivery: %1$@ → %2$@"), arguments: [
                ApprovalCopy.deliveryTarget(delivery.before), ApprovalCopy.deliveryTarget(delivery.after)]))
        }
        if let mask = component.maskChange {
            changes.append(ApprovalLine(format: appLocalized("Masking: %1$@ → %2$@"),
                plain: [ApprovalCopy.masking(mask.before), ApprovalCopy.masking(mask.after)]))
        } else if let masked = component.resultingMasking {
            changes.append(ApprovalLine(format: appLocalized("Masking: %@"), plain: [ApprovalCopy.masking(masked)]))
        }
        return Line(tag: component.tag, text: text, changes: changes)
    }

    /// One label column for every card in the current language, wide enough
    /// for the longest label.
    static func labelWidth() -> CGFloat {
        let labels = ["Requested by", "Purpose", "Command", "Runs in", "Hands over", "Contents", "Instructions",
                      "Changes", "Group", "Value", "Entire group", "Expires", "iPhone", "File"].map { appLocalized($0) }
            + [appLocalizedFormat("%lld minutes", 999), appLocalizedFormat("Step %lld", 64)]
        let font = NSFont.systemFont(ofSize: 12)
        return ceil(labels.map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0) + 1
    }
}
