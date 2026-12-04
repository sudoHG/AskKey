import Foundation
import AskKeyBroker
import AskKeyDevices

/// Shared wording for approval cards and the pending list. Names are quoted
/// with “ ” in both languages, as on the v0.2 card.
enum ApprovalCopy {
    /// A requester's name is shortened to this many bytes, so the title's
    /// App-provided action and credential name stay in view.
    static let requesterByteCap = 64

    static func requester(_ request: BrokerApprovalOperationRequest) -> String {
        requester(declared: request.callerName) ?? appLocalized("Local Agent")
    }

    /// A self-declared caller name as every Mac surface shows it; nil when
    /// absent. Its double quotes are escaped too, so it can't close the
    /// quotes the App puts around it and read as the App's own sentence.
    static func requester(declared name: String?) -> String? {
        declared(name.map { escaping($0, where: quotes.contains) }, cap: requesterByteCap)
    }

    private static let quotes: Set<Unicode.Scalar> = ["\"", "\u{201C}", "\u{201D}", "\u{201E}", "\u{201F}", "\u{2033}",
                                                      "\u{2036}", "\u{275D}", "\u{275E}", "\u{301D}", "\u{301E}", "\u{301F}",
                                                      "\u{FF02}"]

    /// Default-ignorable code points draw nothing, so the card escapes them
    /// as it does format characters; emoji variation selectors still draw
    /// their emoji, so they stay.
    private static func isInvisible(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.isDefaultIgnorableCodePoint && scalar != "\u{FE0E}" && scalar != "\u{FE0F}"
    }

    /// The matching scalars in the `\x` form of `ApprovalText`.
    private static func escaping(_ text: String, where matches: (Unicode.Scalar) -> Bool) -> String {
        guard text.unicodeScalars.contains(where: matches) else { return text }
        var result = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            guard matches(scalar) else { result.append(scalar); continue }
            for byte in String(scalar).utf8 { result.append(contentsOf: String(format: "\\x%02x", byte).unicodeScalars) }
        }
        return String(result)
    }

    /// `ApprovalText.escaped`, plus the invisible characters it leaves.
    private static func cardEscaped(_ text: String) -> String {
        ApprovalText.escaped(escaping(text, where: isInvisible))
    }

    /// Usage instructions as a card shows them: escaped like declared text
    /// but keeping line feeds and tabs, so nothing in them is invisible.
    static func instructions(_ text: String) -> String {
        text.components(separatedBy: "\n").map { line in
            line.components(separatedBy: "\t").map(cardEscaped).joined(separator: "\t")
        }.joined(separator: "\n")
    }

    /// A self-declared purpose as Details shows it; nil when absent.
    static func purpose(_ request: BrokerApprovalOperationRequest) -> String? {
        declared(request.callerPurpose, cap: ApprovalRequest.Cap.purpose)
    }

    /// Request-declared text is trimmed, escaped and shortened as a paired
    /// iPhone's card does it (ADR 0014), so control, format, line-break and
    /// other invisible characters can't reorder or hide the text around them.
    static func declared(_ text: String?, cap: Int) -> String? {
        BrokerDeclaration.sanitized(text).map { ApprovalText.fitted(escaping($0, where: isInvisible), cap: cap).text }
    }

    /// A credential, item or group name in card text: escaped like declared
    /// text but never shortened, since it names what is approved.
    static func escapedName(_ name: String) -> String {
        cardEscaped(name)
    }

    static func quoted(_ name: String) -> String {
        "“" + escapedName(name) + "”"
    }

    static func group(_ name: String?) -> String {
        quoted(name ?? appLocalized("Ungrouped"))
    }

    /// Rule-5 delivery wording; the variable name is the code argument.
    static func delivery(_ delivery: BrokerComponentDelivery) -> ApprovalLine {
        switch delivery {
        case .environmentVariable(let variable):
            return ApprovalLine(format: appLocalized("given to programs as environment variable %@"), code: [variable])
        case .temporaryFile(let variable):
            return ApprovalLine(format: appLocalized("given to programs as a temporary file (path in %@)"), code: [variable])
        case .none:
            return ApprovalLine(appLocalized("stored only, not delivered to programs"))
        }
    }

    /// The short form for a delivery's before → after line.
    static func deliveryTarget(_ delivery: BrokerComponentDelivery) -> ApprovalLine {
        switch delivery {
        case .environmentVariable(let variable):
            return ApprovalLine(format: appLocalized("environment variable %@"), code: [variable])
        case .temporaryFile(let variable):
            return ApprovalLine(format: appLocalized("temporary file %@"), code: [variable])
        case .none:
            return ApprovalLine(appLocalized("not delivered"))
        }
    }

    static func masking(_ masked: Bool) -> String {
        masked ? appLocalized("on") : appLocalized("off")
    }

    /// Keep names and short phrases together without changing semantic copy.
    @MainActor static func wrapping(_ text: String) -> String {
        exportableWrapping(text).display
    }

    @MainActor static func exportableWrapping(_ text: String) -> WrappedText {
        let pattern = [
            "“[^”]*”(?:的(?:新)?值|的\\s+\\S+)?", // i18n-literal: Chinese value suffixes are layout tokens.
            "(?:组里有\\s*|合并后共\\s*)?[（(]?\\d+\\s*个(?:对\\s*Agent\\s*隐藏|隐藏的凭证|凭证)[）)]?", // i18n-literal: Counted phrases stay together.
            "\\(?\\d+\\s+(?:hidden(?:\\s+from\\s+agents)?|credentials?)\\)?",
            "会动到\\s*\\d+\\s*个隐藏的凭证|\\s*的(?:新)?值", // i18n-literal: Chinese phrases are layout tokens.
            "环境变量|交给程序|不交付|被拒绝|移到|无法撤销|看不到|修改或删除仍需你批准", // i18n-literal: Chinese phrases are layout tokens.
        ].joined(separator: "|")
        let quoted = try? NSRegularExpression(pattern: pattern)
        var result = WrappedText(text)
        for match in (quoted?.matches(in: text, range: NSRange(text.startIndex..., in: text)) ?? []).reversed() {
            result.keepUnbroken(match.range)
        }
        let keys = AppLanguage.resolve(mode: AppLanguage.current) == "zh-Hans"
            ? ["%@ (not verified)", "hidden from agents", "Ungrouped", "Credential", "Group", "Instructions"]
            : []
        return keys.reduce(result) { result, key in
            let term = key == "%@ (not verified)" ? appLocalizedFormat(key, "") : appLocalized(key)
            var result = result
            let matches = result.display.ranges(of: term)
            for range in matches.reversed() { result.keepUnbroken(range) }
            return result
        }
    }

    /// UTF-16 boundary map: generated layout characters never enter exports,
    /// while identical characters supplied by the requester are preserved.
    struct WrappedText {
        private(set) var display: String
        private(set) var offsets: [Int]

        init(_ text: String) {
            display = text
            offsets = Array(0...text.utf16.count)
        }

        mutating func keepUnbroken(_ range: NSRange) {
            guard let stringRange = Range(range, in: display) else { return }
            let text = String(display[stringRange])
            var replacement = ""
            var boundaries = [offsets[range.location]]
            var position = range.location
            for (index, character) in text.enumerated() {
                if index > 0 {
                    replacement += "\u{2060}"
                    boundaries.append(offsets[position])
                }
                replacement += String(character).replacingOccurrences(of: " ", with: "\u{00a0}")
                for _ in String(character).utf16 {
                    position += 1
                    boundaries.append(offsets[position])
                }
            }
            display.replaceSubrange(stringRange, with: replacement)
            offsets.replaceSubrange(range.location...NSMaxRange(range), with: boundaries)
        }

    }

    static func unbroken(_ text: String) -> String {
        text.replacingOccurrences(of: " ", with: "\u{00A0}").map(String.init).joined(separator: "\u{2060}")
    }

    /// "3 credentials (2 hidden from agents)"; the clause is omitted at zero.
    static func members(_ count: Int, hidden: Int) -> String {
        let members = count == 1
            ? appLocalizedFormat("%lld credential", count)
            : appLocalizedFormat("%lld credentials", count)
        if count == 1, hidden == 1 { return appLocalized("Approval single hidden member") }
        return hidden > 0 ? appLocalizedFormat("%1$@ with %2$lld hidden from agents", members, hidden) : members
    }

    static func sentences(_ parts: [String]) -> String {
        parts.joined(separator: appLocalized("Sentence separator"))
    }

    /// "A, B and C" in the current language.
    static func list(_ items: [String]) -> String {
        guard let last = items.last else { return "" }
        guard items.count > 1 else { return last }
        return appLocalizedFormat("%1$@ and %2$@", items.dropLast().joined(separator: appLocalized("List separator")), last)
    }

    /// Starts English text with a capital letter; Chinese is unchanged.
    static func capitalized(_ text: String) -> String {
        text.prefix(1).uppercased() + text.dropFirst()
    }

    /// Names that the vault treats as the same item or group.
    static func matchKey(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping
            .folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }
}

private extension String {
    func ranges(of term: String) -> [NSRange] {
        guard !term.isEmpty else { return [] }
        var ranges: [NSRange] = []
        var start = startIndex
        while start < endIndex, let range = range(of: term, range: start..<endIndex) {
            ranges.append(NSRange(range, in: self))
            start = range.upperBound
        }
        return ranges
    }
}

/// One line of card text in which variable names render as code.
struct ApprovalLine: Equatable {
    struct Segment: Equatable {
        let text: String
        let code: Bool
    }

    let segments: [Segment]

    var plainText: String { segments.map(\.text).joined() }

    init(_ text: String) {
        segments = text.isEmpty ? [] : [Segment(text: text, code: false)]
    }

    /// Splits a localized `%@` format; arguments listed in `code` render as code.
    init(format: String, plain: [String] = [], code: [String] = []) {
        let arguments = plain + code
        segments = EmphasizedSentence(format: format, arguments: arguments).runs.map { run in
            Segment(text: run.text, code: run.argument.map { $0 >= plain.count } ?? false)
        }
    }

    init(format: String, arguments: [ApprovalLine]) {
        segments = EmphasizedSentence(format: format, arguments: arguments.map(\.plainText)).runs.flatMap { run in
            run.argument.map { arguments[$0].segments } ?? [Segment(text: run.text, code: false)]
        }
    }

    static func codeList(_ names: [String]) -> ApprovalLine {
        guard let last = names.last else { return ApprovalLine("") }
        let tail = ApprovalLine(format: "%@", code: [last])
        guard names.count > 1 else { return tail }
        let head = names.dropLast().map { ApprovalLine(format: "%@", code: [$0]) }.enumerated()
            .reduce(ApprovalLine("")) { result, entry in
                result + (entry.offset == 0 ? ApprovalLine("") : ApprovalLine(appLocalized("List separator"))) + entry.element
            }
        return ApprovalLine(format: appLocalized("Approval list conjunction"), arguments: [head, tail])
    }

    private init(segments: [Segment]) { self.segments = segments }

    static func + (lhs: ApprovalLine, rhs: ApprovalLine) -> ApprovalLine {
        ApprovalLine(segments: lhs.segments + rhs.segments)
    }
}

/// Status labels in Details, at the text size on a neutral background.
/// Color carries risk, not novelty.
enum ApprovalTag: Equatable {
    case unchanged, changed, new, replaced, removed, noChange, merge

    var title: String {
        switch self {
        case .unchanged: return appLocalized("Unchanged")
        case .changed: return appLocalized("Changed")
        case .new: return appLocalized("New")
        case .replaced: return appLocalized("Replaced")
        case .removed: return appLocalized("Removed")
        case .noChange: return appLocalized("No change")
        case .merge: return appLocalized("Merge")
        }
    }
}
