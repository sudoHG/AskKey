import XCTest
@testable import AskKeyBroker
@testable import AskKeyAppKit
import AskKeyVault

/// What a card shows is bound to what is approved: request-declared text is
/// escaped and shortened on every Mac surface, a write's summary names each
/// delivery and masking change, and a write without its summary can't be
/// approved.
@MainActor
final class ApprovalDisplayBindingTests: AskKeyAppTestCase {
    private typealias Fixtures = ApprovalCardFixtures

    /// A requester name built to read as the trusted half of the title.
    static let hostileCaller = "Codex” wants to use “staging-db" + String(repeating: "\u{2028}", count: 1_000) + "Codex"
    static let hostilePurpose = "Deploy\u{202E}gnigats\u{2029}" + String(repeating: "\n", count: 200) + "now"

    static func request(_ operation: BrokerApprovalOperation, caller: String? = hostileCaller,
                        purpose: String? = hostilePurpose) -> BrokerApprovalOperationRequest {
        BrokerApprovalOperationRequest(
            operationID: "synthetic-hostile-\(operation.rawValue)",
            credentialID: operation == .organize ? "" : "synthetic-credential",
            targetID: operation == .organize ? "credential-library" : "synthetic-credential",
            operation: operation, payloadDigest: String(repeating: "a", count: 64),
            credentialName: operation == .organize ? nil : "prod-db", callerName: caller, callerPurpose: purpose,
            display: operation == .read ? Fixtures.display(command: "psql -h db.internal") : nil,
            organizationCredentialIDs: operation == .organize ? [] : nil)
    }

    private func assertDisplaySafe(_ text: String, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
        let unsafe = text.unicodeScalars.filter {
            CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0)
        }
        XCTAssertTrue(unsafe.isEmpty, "\(message): \(unsafe.map { String($0.value, radix: 16) })", file: file, line: line)
    }

    func testDeclaredTextIsEscapedAndShortenedLikeTheIPhone() {
        let requester = ApprovalCopy.requester(Self.request(.read))
        assertDisplaySafe(requester, "requester")
        XCTAssertLessThanOrEqual(requester.utf8.count, ApprovalCopy.requesterByteCap)
        XCTAssertTrue(requester.hasPrefix("Codex\\xe2\\x80\\x9d wants to use"), requester)
        XCTAssertTrue(requester.hasSuffix("\\xe2\\x80\\xa8Codex"), "a long name keeps both ends: \(requester)")
        let bidi = ApprovalCopy.requester(Self.request(.read, caller: "Codex\u{202E}\u{2066}x"))
        XCTAssertEqual(bidi, "Codex\\xe2\\x80\\xae\\xe2\\x81\\xa6x")
        let overlong = ApprovalCopy.requester(Self.request(.read, caller: String(repeating: "x", count: 4_096)))
        XCTAssertEqual(overlong.utf8.count, ApprovalCopy.requesterByteCap)
        XCTAssertEqual(ApprovalCopy.requester(Self.request(.read, caller: "  Codex  ")), "Codex")
        Fixtures.withLanguages { _ in
            XCTAssertEqual(ApprovalCopy.requester(Self.request(.read, caller: " \n ")), appLocalized("Local Agent"))
        }
        let purpose = ApprovalCopy.purpose(Self.request(.read))
        assertDisplaySafe(purpose ?? "", "purpose")
        XCTAssertTrue(purpose?.hasPrefix("Deploy\\xe2\\x80\\xaegnigats\\xe2\\x80\\xa9\\x0a") == true)
    }

    func testTheRequesterCannotCloseTheAppsQuotes() {
        let previous = AppLanguage.current
        defer { AppLanguage.current = previous }
        AppLanguage.current = "en"
        let caller = "Codex” wants to use “staging-db” via “Codex"
        XCTAssertLessThan(caller.utf8.count, ApprovalCopy.requesterByteCap)
        let title = FrozenAgentApprovalPrompt(request: Self.request(.read, caller: caller, purpose: nil),
            trustedCredentialName: "prod-db", timedAllowanceEnabled: false, finish: { _ in }).presentation.content.title
        // Only the App's own two pairs of quotes remain, around the requester and the credential.
        XCTAssertEqual(title.filter { $0 == "“" }.count, 2, title)
        XCTAssertEqual(title.filter { $0 == "”" }.count, 2, title)
        XCTAssertTrue(title.hasPrefix("“Codex\\xe2\\x80\\x9d wants to use "), title)
        XCTAssertTrue(title.hasSuffix("” wants to use “prod-db”"), title)
        let escaped: [(String, String)] = [("\"", "\\x22"), ("\u{201C}", "\\xe2\\x80\\x9c"), ("\u{201D}", "\\xe2\\x80\\x9d"),
            ("\u{201E}", "\\xe2\\x80\\x9e"), ("\u{201F}", "\\xe2\\x80\\x9f"), ("\u{2033}", "\\xe2\\x80\\xb3"),
            ("\u{FF02}", "\\xef\\xbc\\x82"), ("\u{301D}", "\\xe3\\x80\\x9d")]
        for (quote, expected) in escaped {
            XCTAssertEqual(ApprovalCopy.requester(Self.request(.read, caller: "A\(quote)B")), "A\(expected)B")
        }
        XCTAssertEqual(ApprovalCopy.requester(Self.request(.read, caller: "Claude Code's agent")), "Claude Code's agent")
    }

    func testDefaultIgnorableCharactersAreEscapedButEmojiStillRender() {
        let previous = AppLanguage.current
        defer { AppLanguage.current = previous }
        AppLanguage.current = "en"
        let title = FrozenAgentApprovalPrompt(request: Self.request(.read, caller: "Co\u{3164}dex \u{26A0}\u{FE0F}", purpose: nil),
            trustedCredentialName: "prod\u{FE00}db \u{26A0}\u{FE0F}", timedAllowanceEnabled: false, finish: { _ in })
            .presentation.content.title
        XCTAssertEqual(title, "“Co\\xe3\\x85\\xa4dex \u{26A0}\u{FE0F}” wants to use “prod\\xef\\xb8\\x80db \u{26A0}\u{FE0F}”")
        let pending = PendingRequestPresentation(approval: BrokerPendingApproval(requestID: "synthetic", capability: "synthetic",
            request: Self.request(.modify, caller: "Codex", purpose: nil), trustedCredentialName: "prod\u{FE00}db"))
        XCTAssertTrue(pending.sentence.plainText.contains("prod\\xef\\xb8\\x80db"))
        XCTAssertEqual(ApprovalCopy.purpose(Self.request(.read, purpose: "Deploy\u{034F}\u{180B}\u{17B4} now")),
                       "Deploy\\xcd\\x8f\\xe1\\xa0\\x8b\\xe1\\x9e\\xb4 now")
        XCTAssertEqual(ApprovalCopy.instructions("Use\u{E0100} for staging.\n\u{26A0}\u{FE0F} Keep it out of logs."),
                       "Use\\xf3\\xa0\\x84\\x80 for staging.\n\u{26A0}\u{FE0F} Keep it out of logs.")
        let create = FrozenWriteSummaryContent(summary: BrokerCredentialWriteSummary(credentialName: "prod-db",
            operation: .create, before: [], after: [Fixtures.component("TOKEN\u{FE00}", bytes: 1, .none)],
            beforeDigest: nil, afterDigest: "after", afterGroup: "Ops\u{FFA0}", createsGroup: true), requester: "Codex")
        XCTAssertEqual(create.components.map(\.name), ["TOKEN\\xef\\xb8\\x80"])
        XCTAssertEqual(create.subtitle, "In the new group “Ops\\xef\\xbe\\xa0”")
    }

    func testHostileUsageInstructionsAreVisibleOnTheCard() {
        let hidden = "Use for staging.\u{E0020}\u{E0049}\u{E0067}\u{E006E}\u{E006F}\u{E0072}\u{E0065}\u{202E}x\u{2028}y"
        let create = FrozenWriteSummaryContent(summary: BrokerCredentialWriteSummary(credentialName: "prod-db",
            operation: .create, before: [], after: [Fixtures.token], beforeDigest: nil, afterDigest: "after",
            afterUsageInstructions: "Line one\n\t" + hidden), requester: "Codex")
        XCTAssertTrue(create.instructions.hasPrefix("Line one\n\tUse for staging.\\xf3\\xa0\\x80\\xa0\\xf3\\xa0\\x81\\x89"),
                      create.instructions)
        XCTAssertTrue(create.instructions.hasSuffix("\\xe2\\x80\\xaex\\xe2\\x80\\xa8y"), create.instructions)
        let invisible = create.instructions.unicodeScalars.filter {
            $0 != "\n" && $0 != "\t" && (CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0))
        }
        XCTAssertTrue(invisible.isEmpty, "only line feeds and tabs stay as they are")
        let modify = FrozenWriteSummaryContent(summary: BrokerCredentialWriteSummary(credentialName: "prod-db",
            operation: .modify, before: [Fixtures.token], after: [Fixtures.token], beforeDigest: "same", afterDigest: "same",
            beforeUsageInstructions: "Use for staging.", afterUsageInstructions: hidden), requester: "Codex")
        let diff = modify.instructionsDiff
        XCTAssertNotNil(diff)
        let before = diff?.before.map(\.text).joined() ?? ""
        let after = diff?.after.map(\.text).joined() ?? ""
        XCTAssertEqual(before, "Use for staging.")
        XCTAssertTrue(after.contains("\\xf3\\xa0\\x80\\xa0") && after.contains("\\xe2\\x80\\xae"), after)
        XCTAssertNotEqual(before, after, "a change hidden in format characters is visible")
    }

    func testEveryCardTitleKeepsTheCredentialNameAndEscapesTheRequester() {
        Fixtures.withLanguages { language in
            let prompts: [FrozenAgentApprovalPrompt] = [
                .init(request: Self.request(.read), trustedCredentialName: "prod-db", timedAllowanceEnabled: true, finish: { _ in }),
                .init(request: Self.request(.create), timedAllowanceEnabled: true, writeSummary: Fixtures.createSummary,
                      finish: { _ in }),
                .init(request: Self.request(.modify), timedAllowanceEnabled: true, writeSummary: Fixtures.valueSummary,
                      finish: { _ in }),
                .init(request: Self.request(.delete), timedAllowanceEnabled: true, writeSummary: Fixtures.deleteSummary,
                      finish: { _ in }),
                .init(request: Self.request(.organize), timedAllowanceEnabled: true,
                      organizationSummary: Fixtures.regularOrganization, finish: { _ in }),
            ]
            for prompt in prompts {
                let presentation = prompt.presentation
                let operation = prompt.request.operation.rawValue
                assertDisplaySafe(presentation.content.title, "\(language) \(operation) title")
                if prompt.request.operation != .organize {
                    XCTAssertTrue(presentation.content.title.contains("prod-db"), "\(language) \(operation)")
                }
                XCTAssertLessThan(presentation.content.title.utf8.count, 200, "\(language) \(operation): the title stays short")
                for row in presentation.details.rows {
                    if case .text(let text) = row.value { assertDisplaySafe(text, "\(language) \(operation) \(row.label)") }
                    assertDisplaySafe(row.note?.plainText ?? "", "\(language) \(operation) \(row.label) note")
                }
            }
        }
    }

    func testPendingListAndAccessRecordsEscapeTheRequester() {
        Fixtures.withLanguages { language in
            for operation in [BrokerApprovalOperation.read, .modify, .organize] {
                let pending = BrokerPendingApproval(requestID: "synthetic", capability: "synthetic",
                    request: Self.request(operation), trustedCredentialName: "prod-db")
                let sentence = PendingRequestPresentation(approval: pending).sentence.plainText
                assertDisplaySafe(sentence, "\(language) pending \(operation)")
                if operation != .organize { XCTAssertTrue(sentence.contains("prod-db")) }
            }
            let records = [CredentialAccessEvent(timestamp: Date(), credentialID: "synthetic-credential", operation: .runtimeRead,
                result: .allowed, callerHint: Self.hostileCaller, declaredPurpose: Self.hostilePurpose,
                executableBasename: "psql")]
            let presentation = AccessRecordPresentation(records: records, credentialName: { _ in "prod-db" })
            let sentence = presentation.sections.first?.rows.first?.sentence.plainText
            assertDisplaySafe(sentence ?? "\n", "\(language) access record")
            XCTAssertTrue(sentence?.contains("prod-db") == true)
        }
    }

    func testCredentialNamesInTitlesAreEscapedButNeverShortened() {
        let name = "prod" + String(repeating: "\u{2028}", count: 40) + "db"
        let prompt = FrozenAgentApprovalPrompt(request: Self.request(.read, caller: "Codex", purpose: nil),
            trustedCredentialName: name, timedAllowanceEnabled: false, finish: { _ in })
        let title = prompt.presentation.content.title
        assertDisplaySafe(title, "title")
        XCTAssertTrue(title.contains("prod" + String(repeating: "\\xe2\\x80\\xa8", count: 40) + "db"))
        let create = FrozenWriteSummaryContent(summary: BrokerCredentialWriteSummary(credentialName: "prod-db",
            operation: .create, before: [], after: [Fixtures.component("A\u{2028}B", bytes: 1, .none)],
            beforeDigest: nil, afterDigest: "after", afterGroup: "Ops\u{2029}Team", createsGroup: true), requester: "Codex")
        XCTAssertEqual(create.components.map(\.name), ["A\\xe2\\x80\\xa8B"])
        assertDisplaySafe(create.subtitle ?? "\n", "a new group in the subtitle")
        let moves = FrozenOrganizationSummaryContent(summary: BrokerOrganizationSummary(operations: (1...3).map {
            .move(credential: "Service \($0)", from: nil, to: "Ops\u{2028}Team")
        }), requester: "Codex")
        assertDisplaySafe(moves.subtitle, "a group in the organize subtitle")
        XCTAssertTrue(moves.subtitle.contains("Ops\\xe2\\x80\\xa8Team"))
    }

    func testWriteAndOrganizeCardsWithoutTheirSummaryOfferOnlyDeny() {
        for operation in [BrokerApprovalOperation.create, .modify, .delete, .organize] {
            let prompt = FrozenAgentApprovalPrompt(request: Fixtures.request(operation), timedAllowanceEnabled: true,
                                                   finish: { _ in })
            XCTAssertTrue(prompt.lacksSummary, "\(operation)")
        }
        XCTAssertFalse(FrozenAgentApprovalPrompt(request: Fixtures.request(.read, display: Fixtures.display()),
            timedAllowanceEnabled: true, finish: { _ in }).lacksSummary)
        XCTAssertFalse(Fixtures.prompt(.modifyValue).lacksSummary)
        XCTAssertFalse(Fixtures.prompt(.organize).lacksSummary)
        XCTAssertFalse(Self.filePrompt(.modify).lacksSummary, "a standalone file write has its own summary")
    }

    func testStandaloneFileWritesHaveTheirOwnSummary() {
        let previous = AppLanguage.current
        defer { AppLanguage.current = previous }
        AppLanguage.current = "en"
        let replace = Self.filePrompt(.modify).presentation
        XCTAssertEqual(replace.content.title, "“Claude Code” wants to replace the value of “Staging API”")
        XCTAssertEqual(replace.content.subtitle, "The old value can’t be recovered")
        XCTAssertEqual(replace.buttons.map(\.title), ["Replace", "Deny"])
        XCTAssertEqual(replace.buttons.first?.role, .destructive)
        XCTAssertEqual(replace.details.rows.map(\.label), ["Requested by", "Purpose", "File", "Value"])
        XCTAssertEqual(replace.details.rows[2].value, .text("staging\\x0a.pem · 1234 B"))
        let create = Self.filePrompt(.create).presentation
        XCTAssertEqual(create.content.title, "“Claude Code” wants to create the credential “Staging API”")
        XCTAssertNil(create.content.subtitle)
        XCTAssertEqual(create.buttons.map(\.title), ["Create", "Deny"])
        XCTAssertEqual(create.details.rows.map(\.label), ["Requested by", "Purpose", "File", "Value"])
    }

    // MARK: Write summaries

    /// Stored items as the Vault summarizes them before approval: delivery
    /// from metadata, masking and value unknown.
    static func stored(_ name: String, _ delivery: BrokerComponentDelivery) -> BrokerCredentialComponentSummary {
        .init(name: name, payloadKind: .text, byteCount: nil, delivery: delivery, masked: nil, valueChanged: false)
    }

    static func upsert(_ name: String, _ delivery: BrokerComponentDelivery, masked: Bool = true) -> BrokerCredentialComponentSummary {
        .init(name: name, payloadKind: .text, byteCount: 21, delivery: delivery, masked: masked,
              valueDigest: "digest-\(name)-new", valueChanged: true)
    }

    static func modification(_ after: [BrokerCredentialComponentSummary]) -> BrokerCredentialWriteSummary {
        .init(credentialName: "aws-prod", operation: .modify,
              before: [stored("region", .environmentVariable("AWS_REGION")), stored("token", .environmentVariable("AWS_SESSION_TOKEN"))],
              after: after, beforeDigest: nil, afterDigest: "after",
              beforeUsageInstructions: "Synthetic account only.", afterUsageInstructions: "Synthetic account only.")
    }

    /// A value replacement that also moves the value to another variable.
    static let deliveryChange = modification([upsert("region", .environmentVariable("AWS_ENDPOINT_URL")),
                                              stored("token", .environmentVariable("AWS_SESSION_TOKEN"))])

    static func deliveryChangePrompt(expanded: Bool = false) -> FrozenAgentApprovalPrompt {
        .init(request: Fixtures.request(.modify, name: "aws-prod", purpose: "Rotate the synthetic region"),
              expiresAt: Date().addingTimeInterval(299), timedAllowanceEnabled: true, writeSummary: deliveryChange,
              revealMaterial: { throw CancellationError() }, detailsExpanded: expanded, finish: { _ in })
    }

    private func changes(_ presentation: FrozenAgentApprovalPrompt.Presentation) -> [ApprovalDetailsContent.Line] {
        for row in presentation.details.rows where row.label == appLocalized("Changes") {
            if case .lines(let lines) = row.value { return lines }
        }
        return []
    }

    func testAReplacedValueWithANewDeliveryIsNotAValueOnlyChange() {
        let content = FrozenWriteSummaryContent(summary: Self.deliveryChange, requester: "Claude Code")
        XCTAssertEqual(content.components.map(\.tag), [.replaced, .unchanged])
        XCTAssertEqual(content.components[0].deliveryChange,
                       .init(before: .environmentVariable("AWS_REGION"), after: .environmentVariable("AWS_ENDPOINT_URL")))
        XCTAssertNil(content.components[0].maskChange, "an unknown stored masking is never compared")
        XCTAssertNil(content.components[0].resultingMasking, "a masked result is not listed")
        XCTAssertFalse(content.valueOnlyChange)
        XCTAssertTrue(content.isDestructive)
        Fixtures.withLanguages { language in
            let presentation = Self.deliveryChangePrompt().presentation
            XCTAssertEqual(presentation.buttons.first?.role, .destructive)
            let lines = changes(presentation)
            XCTAssertEqual(lines.map(\.tag), [.replaced])
            XCTAssertEqual(lines.first?.changes.count, 1)
            if language == "en" {
                XCTAssertEqual(presentation.content.title, "“Claude Code” wants to change “aws-prod”")
                XCTAssertEqual(presentation.content.subtitle,
                               "Replaces 1 value, changes the delivery of 1 item; the old value can’t be recovered")
                XCTAssertEqual(presentation.buttons.map(\.title), ["Change", "Deny"])
                XCTAssertEqual(lines.first?.changes.first?.plainText,
                               "Delivery: environment variable AWS_REGION → environment variable AWS_ENDPOINT_URL")
            } else {
                XCTAssertEqual(presentation.content.subtitle, "替换 1 项的值，更改 1 项的交付方式，旧值无法找回") // i18n-literal: Chinese subtitle.
                XCTAssertEqual(lines.first?.changes.first?.plainText,
                               "交付方式：环境变量 AWS_REGION → 环境变量 AWS_ENDPOINT_URL") // i18n-literal: Chinese delivery change.
            }
            XCTAssertEqual(lines.first?.changes.first?.segments.filter(\.code).map(\.text), ["AWS_REGION", "AWS_ENDPOINT_URL"])
        }
    }

    func testMaskingAndSettingsOnlyChangesAreNamedWithBeforeAndAfter() {
        let previous = AppLanguage.current
        defer { AppLanguage.current = previous }
        AppLanguage.current = "en"
        // The Vault doesn't read stored masking before approval: no before → after is claimed.
        let unmasked = FrozenWriteSummaryContent(summary: Self.modification([
            Self.upsert("region", .environmentVariable("AWS_REGION"), masked: false),
            Self.stored("token", .environmentVariable("AWS_SESSION_TOKEN"))]), requester: "Claude Code")
        XCTAssertNil(unmasked.components[0].maskChange)
        XCTAssertEqual(unmasked.components[0].resultingMasking, false)
        XCTAssertTrue(unmasked.valueOnlyChange, "an unknown stored masking is not counted as a change")
        XCTAssertEqual(unmasked.subtitle, "The old value can’t be recovered")
        let masked = FrozenWriteSummaryContent(summary: Self.modification([
            Self.upsert("region", .environmentVariable("AWS_REGION")),
            Self.stored("token", .environmentVariable("AWS_SESSION_TOKEN"))]), requester: "Claude Code")
        XCTAssertNil(masked.components[0].maskChange)
        XCTAssertNil(masked.components[0].resultingMasking, "a masked result is not listed")
        // Both states known: a real change, named and counted.
        let known = BrokerCredentialWriteSummary(credentialName: "aws-prod", operation: .modify,
            before: [.init(name: "region", payloadKind: .text, byteCount: 9, delivery: .environmentVariable("AWS_REGION"),
                           masked: true, valueDigest: "same")],
            after: [.init(name: "region", payloadKind: .text, byteCount: 9, delivery: .environmentVariable("AWS_REGION"),
                          masked: false, valueDigest: "same")], beforeDigest: "same", afterDigest: "same")
        let changed = FrozenWriteSummaryContent(summary: known, requester: "Claude Code")
        XCTAssertEqual(changed.components[0].maskChange, .init(before: true, after: false))
        XCTAssertEqual(changed.components.map(\.tag), [.changed])
        XCTAssertEqual(changed.subtitle, "Changes the masking of 1 item")
        XCTAssertEqual(changes(Fixtures.write(.modify, known).presentation).first?.changes.map(\.plainText),
                       ["Masking: on → off"])

        let moved = BrokerCredentialComponentSummary(name: "region", payloadKind: .text, byteCount: nil,
            delivery: .temporaryFile("AWS_REGION_FILE"), masked: nil, valueChanged: false)
        let settingsOnly = Self.modification([moved, Self.stored("token", .environmentVariable("AWS_SESSION_TOKEN"))])
        let content = FrozenWriteSummaryContent(summary: settingsOnly, requester: "Claude Code")
        XCTAssertEqual(content.components.map(\.tag), [.changed, .unchanged])
        XCTAssertEqual(content.subtitle, "Changes the delivery of 1 item")
        XCTAssertFalse(content.isDestructive)

        let prompt = FrozenAgentApprovalPrompt(request: Fixtures.request(.modify, name: "aws-prod"), timedAllowanceEnabled: true,
            writeSummary: Self.modification([Self.upsert("region", .none, masked: false),
                                             Self.stored("token", .environmentVariable("AWS_SESSION_TOKEN"))]), finish: { _ in })
        XCTAssertEqual(changes(prompt.presentation).first?.changes.map(\.plainText),
                       ["Delivery: environment variable AWS_REGION → not delivered", "Masking: off"])
    }

    func testANewItemSaysWhereItsValueGoes() {
        let previous = AppLanguage.current
        defer { AppLanguage.current = previous }
        AppLanguage.current = "en"
        let lines = changes(Fixtures.prompt(.modifyAdded).presentation)
        XCTAssertEqual(lines.map(\.tag), [.new])
        XCTAssertEqual(lines.first?.text.plainText, "CERT · given to programs as a temporary file (path in RELEASE_CERT_FILE)")
    }

    static func filePrompt(_ operation: BrokerApprovalOperation) -> FrozenAgentApprovalPrompt {
        let file = BrokerFileWriteSummary(targetID: "synthetic-credential", operation: operation, payloadKind: .file,
            originalFilename: "staging\n.pem", byteCount: 1_234, previousDigest: operation == .modify ? "old" : nil,
            digest: "new", payloadMasked: true, state: .pending)
        return FrozenAgentApprovalPrompt(request: Fixtures.request(operation), timedAllowanceEnabled: true,
                                         fileWriteSummary: file, finish: { _ in })
    }
}
