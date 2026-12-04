import Foundation
import AskKeyDevices
import AskKeyVault

/// Access records as date-grouped rows: a time, one sentence and one
/// colored result. A request a paired iPhone decided adds one detail line
/// naming that device (ADR 0014).
struct AccessRecordPresentation: Equatable {
    struct Row: Equatable {
        let id: Int
        let time: String
        let sentence: EmphasizedSentence
        /// "Approved on “iPhone”" or "Denied on “iPhone”"; nil when the
        /// request was decided on this Mac.
        let detail: String?
        let resultTitle: String
        let resultRole: StatusLabel.Role
    }

    struct Section: Equatable {
        let title: String
        let rows: [Row]
    }

    let sections: [Section]

    init(
        records: [CredentialAccessEvent],
        credentialName: (String?) -> String,
        now: Date = Date(),
        calendar: Calendar = .current,
        locale: Locale = AppLanguage.locale(for: AppLanguage.current)
    ) {
        let ordered = records.enumerated().sorted { $0.element.timestamp > $1.element.timestamp }
        var sections: [Section] = []
        var currentDay: Date?
        var rows: [Row] = []
        for (index, event) in ordered {
            let day = calendar.startOfDay(for: event.timestamp)
            if day != currentDay {
                if let currentDay, !rows.isEmpty {
                    sections.append(.init(title: Self.dayTitle(currentDay, now: now, calendar: calendar, locale: locale), rows: rows))
                }
                currentDay = day
                rows = []
            }
            rows.append(Self.row(index: index, event: event, credentialName: credentialName, calendar: calendar, locale: locale))
        }
        if let currentDay, !rows.isEmpty {
            sections.append(.init(title: Self.dayTitle(currentDay, now: now, calendar: calendar, locale: locale), rows: rows))
        }
        self.sections = sections
    }

    static func dayTitle(_ day: Date, now: Date, calendar: Calendar, locale: Locale) -> String {
        let today = calendar.startOfDay(for: now)
        if day == today { return appLocalized("Today") }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: today), day == yesterday {
            return appLocalized("Yesterday")
        }
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = locale
        let sameYear = calendar.component(.year, from: day) == calendar.component(.year, from: today)
        formatter.setLocalizedDateFormatFromTemplate(sameYear ? "MMMdEEE" : "yMMMd")
        return formatter.string(from: day)
    }

    private static func row(
        index: Int,
        event: CredentialAccessEvent,
        credentialName: (String?) -> String,
        calendar: Calendar,
        locale: Locale
    ) -> Row {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = locale
        formatter.dateFormat = "HH:mm"
        let caller = ApprovalCopy.requester(declared: event.callerHint) ?? appLocalized("Local Caller")
        let name = credentialName(event.credentialID)
        let sentence: EmphasizedSentence
        // Denied or failed requests did not happen; describe them as requests.
        let happened = event.result == .allowed
        switch event.operation {
        case .catalog:
            sentence = .init(format: appLocalized("%@ browsed the credential list"), arguments: [caller])
        case .runtimeRead:
            if let executable = event.executableBasename, !executable.isEmpty {
                sentence = .init(
                    format: happened ? appLocalized("%1$@ used %2$@ to run %3$@") : appLocalized("%1$@ asked to use %2$@ to run %3$@"),
                    arguments: [caller, name, executable]
                )
            } else {
                sentence = .init(
                    format: happened ? appLocalized("%1$@ used %2$@") : appLocalized("%1$@ asked to use %2$@"),
                    arguments: [caller, name]
                )
            }
        case .create:
            sentence = .init(
                format: happened ? appLocalized("%1$@ created credential %2$@") : appLocalized("%1$@ asked to create credential %2$@"),
                arguments: [caller, name]
            )
        case .modify:
            sentence = .init(
                format: happened ? appLocalized("%1$@ changed credential %2$@") : appLocalized("%1$@ asked to change credential %2$@"),
                arguments: [caller, name]
            )
        case .delete:
            sentence = .init(
                format: happened ? appLocalized("%1$@ deleted credential %2$@") : appLocalized("%1$@ asked to delete credential %2$@"),
                arguments: [caller, name]
            )
        }
        let result = Self.result(event)
        return .init(
            id: index,
            time: formatter.string(from: event.timestamp),
            sentence: sentence,
            detail: Self.remoteDecision(event),
            resultTitle: result.title,
            resultRole: result.role
        )
    }

    /// The device name as the Mac called it when the record was written:
    /// renaming or removing the device later leaves old records as they were.
    /// Only an Allow or a Deny comes from a paired device. A stored name that
    /// is empty still shows the line, as the approval panel does, so a remote
    /// decision never reads as one made on this Mac.
    static func remoteDecision(_ event: CredentialAccessEvent) -> String? {
        guard let stored = event.deviceName else { return nil }
        let name = DeviceDisplayName.clean(stored)
        switch event.result {
        case .allowed: return appLocalizedFormat("Approved on “%@”", name)
        case .denied: return appLocalizedFormat("Denied on “%@”", name)
        case .expired, .failed, .hiddenNameRejected: return nil
        }
    }

    private static func result(_ event: CredentialAccessEvent) -> (title: String, role: StatusLabel.Role) {
        switch event.result {
        case .allowed:
            let isWrite = [.create, .modify, .delete].contains(event.operation)
            return (isWrite ? appLocalized("Approved") : appLocalized("Allowed"), .accent)
        case .denied: return (appLocalized("Denied"), .warning)
        case .expired: return (appLocalized("Expired without decision"), .neutral)
        case .failed: return (appLocalized("Failed"), .warning)
        case .hiddenNameRejected: return (appLocalized("Hidden"), .neutral)
        }
    }
}
