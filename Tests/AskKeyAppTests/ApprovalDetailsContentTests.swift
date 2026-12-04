import XCTest
import AskKeyBroker
import AskKeyDevices
@testable import AskKeyAppKit

/// Details are one list of label and value rows, in a fixed order per card,
/// that never repeats the title or subtitle.
@MainActor
final class ApprovalDetailsContentTests: AskKeyAppTestCase {
    private typealias Fixtures = ApprovalCardFixtures
    private typealias Card = ApprovalCardFixtures.Card

    private func rows(_ card: Card) -> [ApprovalDetailsContent.Row] {
        Fixtures.prompt(card).presentation.details.rows
    }

    private func labels(_ card: Card) -> [String] {
        rows(card).map(\.label)
    }

    /// The row as plain text: tags lead their line, notes follow on the next.
    private func text(_ value: ApprovalDetailsContent.Value) -> String {
        switch value {
        case .text(let text), .code(let text): return text
        case .lines(let lines):
            return lines.map { line in
                (line.tag.map { $0.title + " " } ?? "") + line.text.plainText + (line.note.map { "\n" + $0 } ?? "")
            }.joined(separator: "\n")
        case .diff(let diff): return "diff: " + diff.removedPhrases.joined(separator: ", ")
        case .revealableValue: return "••••••"
        }
    }

    private func values(_ card: Card) -> [String] {
        rows(card).map { text($0.value) }
    }

    func testReadRowsInBothLanguages() {
        Fixtures.withLanguages { language in
            let scope = FrozenApprovalActions.timedScope(minutes: 30)
            if language == "en" {
                XCTAssertEqual(labels(.readDefault), ["Requested by", "Purpose", "Command", "Runs in", "Hands over", "30 minutes"])
                XCTAssertEqual(values(.readDefault), ["Claude Code (not verified)", "Deploy the staging site (not verified)",
                    "./deploy.sh --env staging", "~/web", "Staging API → environment variable STAGING_API_TOKEN", scope])
                XCTAssertEqual(values(.readFile)[4], "Staging API → temporary file STAGING_CERT_FILE")
                XCTAssertEqual(values(.readBundle)[4],
                    "The delivery mapping is unavailable. This run will be refused. Choose Deny.")
            } else {
                XCTAssertEqual(labels(.readDefault), ["请求方", "用途", "命令", "运行目录", "交出", "30 分钟"]) // i18n-literal: Chinese read labels.
                XCTAssertEqual(values(.readDefault), ["Claude Code（未核实）", "Deploy the staging site（未核实）", // i18n-literal: Chinese read values.
                    "./deploy.sh --env staging", "~/web", "Staging API → 环境变量 STAGING_API_TOKEN", scope]) // i18n-literal: Chinese read values.
                XCTAssertEqual(values(.readFile)[4], "Staging API → 临时文件 STAGING_CERT_FILE") // i18n-literal: Chinese file row.
                XCTAssertEqual(values(.readBundle)[4], "交付映射不可用。本次运行将被拒绝，请选择“拒绝”。") // i18n-literal: Chinese unavailable mapping warning.
            }
            XCTAssertEqual(rows(.readDefault)[2].value, .code("./deploy.sh --env staging"), "the command is monospaced")
            XCTAssertEqual(rows(.readDefault)[3].value, .code("~/web"))
            XCTAssertEqual(labels(.readWithoutTimed).count, 5, "no timed row without the timed option")
            let command = "./deploy.sh " + (1...30).map { "--flag-\($0) value" }.joined(separator: " ")
            let long = ApprovalDetailsContent(request: Fixtures.request(.read, display: Fixtures.display(command: command)),
                                              credentialName: "Staging API")
            XCTAssertEqual(long.rows[2].value, .code(command), "Details show the whole command")
        }
    }

    func testCreateRowsInBothLanguages() {
        Fixtures.withLanguages { language in
            if language == "en" {
                XCTAssertEqual(labels(.create), ["Requested by", "Purpose", "Contents", "Instructions", "Value"])
                XCTAssertEqual(values(.create)[2], [
                    "TOKEN · given to programs as environment variable RELEASE_CHECK_TOKEN",
                    "CERT · given to programs as a temporary file (path in RELEASE_CERT_FILE)",
                    "RECOVERY_CODE · stored only, not delivered to programs",
                ].joined(separator: "\n"))
            } else {
                XCTAssertEqual(labels(.create), ["请求方", "用途", "内容", "说明", "值"]) // i18n-literal: Chinese create labels.
                XCTAssertEqual(values(.create)[2], [
                    "TOKEN · 使用时作为环境变量 RELEASE_CHECK_TOKEN 交给程序", // i18n-literal: Chinese create item.
                    "CERT · 使用时作为临时文件交给程序（路径在 RELEASE_CERT_FILE）", // i18n-literal: Chinese create item.
                    "RECOVERY_CODE · 仅保存，不交付", // i18n-literal: Chinese create item.
                ].joined(separator: "\n"))
            }
            XCTAssertEqual(values(.create)[3], "Use only for the release smoke check. Keep values out of logs.")
            XCTAssertEqual(rows(.create)[4].value, .revealableValue)
            guard case .lines(let items) = rows(.create)[2].value else { return XCTFail("Expected item lines") }
            XCTAssertEqual(items.first?.text.segments.filter(\.code).map(\.text), ["TOKEN", "RELEASE_CHECK_TOKEN"])
            XCTAssertEqual(labels(.createUngrouped).count, 4, "no instructions row when there are none")
        }
    }

    func testRunDirectoryRowKeepsTheFullApprovedPathInBothLanguages() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("synthetic approved project").path
        let display = BrokerApprovalOperationRequest.Display(commandLine: "/bin/pwd", workingDirectory: directory,
            executableBasename: "pwd", environmentVariables: ["TOKEN"], temporaryFileVariables: [])
        Fixtures.withLanguages { language in
            let details = ApprovalDetailsContent(request: Fixtures.request(.read, display: display), credentialName: "Synthetic")
            let label = language == "en" ? "Runs in" : "运行目录" // i18n-literal: Chinese directory label.
            XCTAssertEqual(details.rows.first { $0.label == label }?.value, .code(directory))
        }
    }

    func testChangeRowsListOnlyWhatChanges() {
        Fixtures.withLanguages { language in
            let requester = language == "en" ? ["Requested by", "Purpose"] : ["请求方", "用途"] // i18n-literal: Chinese labels.
            let changes = language == "en" ? "Changes" : "改动" // i18n-literal: Chinese label.
            let instructions = language == "en" ? "Instructions" : "说明" // i18n-literal: Chinese label.
            let group = language == "en" ? "Group" : "分组" // i18n-literal: Chinese label.
            let value = language == "en" ? "Value" : "值" // i18n-literal: Chinese label.
            XCTAssertEqual(labels(.modifyMetadata), requester + [instructions])
            XCTAssertEqual(values(.modifyMetadata)[2], "diff: checks", "the diff names what was deleted")
            XCTAssertEqual(labels(.modifyInstructionsAndGroup), requester + [instructions, group])
            XCTAssertEqual(values(.modifyInstructionsAndGroup)[3], "“Release Tools” → “Operations”")
            XCTAssertEqual(labels(.modifyValue), requester + [changes, value])
            XCTAssertEqual(labels(.modifySomeValues), requester + [changes, value])
            XCTAssertEqual(labels(.modifyAdded), requester + [changes, value])
            XCTAssertEqual(labels(.modifyRemoved), requester + [changes])
            XCTAssertEqual(labels(.modifyMixed), requester + [changes, group, value])
            XCTAssertEqual([values(.modifySomeValues)[2], values(.modifyAdded)[2], values(.modifyRemoved)[2]], language == "en"
                ? ["Replaced TOKEN (old value can’t be recovered)",
                   "New CERT · given to programs as a temporary file (path in RELEASE_CERT_FILE)", "Removed USER (can’t be recovered)"]
                : ["替换 TOKEN（旧值无法找回）", "新增 CERT · 使用时作为临时文件交给程序（路径在 RELEASE_CERT_FILE）", // i18n-literal: Chinese change rows.
                   "移除 USER（无法找回）"]) // i18n-literal: Chinese change rows.
            let newGroup = BrokerCredentialWriteSummary(credentialName: "Release Check", operation: .modify,
                before: [Fixtures.token], after: [Fixtures.token], beforeDigest: "same", afterDigest: "same",
                beforeGroup: "Release Tools", afterGroup: "Operations", createsGroup: true)
            XCTAssertEqual(values(Fixtures.write(.modify, newGroup).presentation.details.rows).last, language == "en"
                ? "“Release Tools” → “Operations” (new group)" : "“Release Tools” → “Operations”（新分组）") // i18n-literal: Chinese new group.
        }
    }

    private func values(_ rows: [ApprovalDetailsContent.Row]) -> [String] {
        rows.map { text($0.value) }
    }

    func testDeleteAndOrganizeRowsInBothLanguages() {
        Fixtures.withLanguages { language in
            XCTAssertEqual(labels(.delete), language == "en"
                ? ["Requested by", "Purpose", "Contents"] : ["请求方", "用途", "内容"]) // i18n-literal: Chinese delete labels.
            XCTAssertEqual(values(.delete)[2], "TOKEN\nUSER")
            XCTAssertEqual(labels(.organize), language == "en"
                ? ["Requested by", "Purpose", "Step 1", "Step 2", "Step 3", "Step 4"]
                : ["请求方", "用途", "第 1 步", "第 2 步", "第 3 步", "第 4 步"]) // i18n-literal: Chinese organize labels.
            XCTAssertEqual(values(.organize)[2], language == "en"
                ? "Create the group “Staging Services”" : "新建分组“Staging Services”") // i18n-literal: Chinese organize step.
            XCTAssertEqual(values(.organizeExistingAndMerge)[2], language == "en"
                ? "No change Create the group “Existing Private Services”\nAlready exists; nothing changes. It has 1 credential (hidden from agents)."
                : "无变化 新建分组“Existing Private Services”\n分组已存在，不做改动。组里有 1 个凭证（对 Agent 隐藏）。") // i18n-literal: Chinese organize step.
            XCTAssertEqual(labels(.organizeTwelveSteps).count, 14)
        }
    }

    func testDetailsDoNotAddDuplicateHeaderRows() {
        Fixtures.withLanguages { language in
            for card in Card.allCases {
                let copy = Fixtures.copy(card)
                for value in values(card) {
                    XCTAssertNotEqual(value, copy.title, "\(language) \(card.rawValue)")
                    if let subtitle = copy.subtitle, card != .modifyValue, card != .modifySomeValues {
                        XCTAssertFalse(value.contains(subtitle), "\(language) \(card.rawValue): \(value)")
                    }
                }
                XCTAssertFalse(labels(card).contains(language == "en" ? "After you approve" : "批准后"), // i18n-literal: Chinese label.
                               "\(language) \(card.rawValue)")
            }
        }
    }

    func testWriteWithoutASummaryStillOffersTheValue() {
        let request = Fixtures.request(.create)
        let details = ApprovalDetailsContent(request: request, credentialName: "Staging API")
        XCTAssertEqual(details.rows.last?.value, .revealableValue)
        XCTAssertEqual(ApprovalDetailsContent(request: Fixtures.request(.delete), credentialName: "Staging API").rows.count, 2)
    }

    /// Details say, per approver, where a read request went (ADR 0014 → Mac App).
    func testReadRowsSayWhereARemoteRequestWentInBothLanguages() throws {
        let sent = Date(timeIntervalSince1970: 2_000_000_000)
        let ids = try (1...3).map { try XCTUnwrap(DeviceID(rawValue: Data(repeating: UInt8($0), count: 16))) }
        let status = RemoteApprovalStatus(approvers: [
            .init(deviceID: ids[0], displayName: "Synthetic iPhone", sentAt: sent, deliveredAt: nil),
            .init(deviceID: ids[1], displayName: "Spare iPhone", sentAt: sent, deliveredAt: sent.addingTimeInterval(60)),
            .init(deviceID: ids[2], displayName: "Third iPhone", sentAt: nil, deliveredAt: nil),
        ])
        Fixtures.withLanguages { language in
            let read = Fixtures.request(.read, display: Fixtures.display(command: "./deploy.sh"))
            let details = ApprovalDetailsContent(request: read, credentialName: "Staging API", remote: status)
            let row = details.rows.last
            XCTAssertEqual(row?.label, "iPhone")
            let time = ApprovalDetailsContent.remoteTime(sent)
            let later = ApprovalDetailsContent.remoteTime(sent.addingTimeInterval(60))
            let expected = language == "en"
                ? "Sent to “Synthetic iPhone” at \(time)\nNot delivered yet\nDelivered to “Spare iPhone” at \(later)\nSending to “Third iPhone”…"
                : "已于 \(time) 发送到“Synthetic iPhone”\n尚未送达\n已于 \(later) 送达“Spare iPhone”\n正在发送到“Third iPhone”…" // i18n-literal: Chinese remote rows.
            XCTAssertEqual(row.map { text($0.value) }, expected)
            let without = ApprovalDetailsContent(request: read, credentialName: "Staging API")
            XCTAssertEqual(details.rows.dropLast().map(\.label), without.rows.map(\.label), "the other rows stay as they were")
            let write = ApprovalDetailsContent(request: Fixtures.request(.create), credentialName: "Staging API", remote: status)
            XCTAssertFalse(write.rows.contains { $0.label == "iPhone" }, "only read requests go to an iPhone")
        }
    }

    func testOneLabelColumnForEveryCard() {
        Fixtures.withLanguages { language in
            let width = ApprovalDetailsContent.labelWidth()
            XCTAssertGreaterThan(width, 30)
            XCTAssertLessThan(width, 100, "\(language): values keep most of the card's width")
            if language == "zh-Hans" { XCTAssertLessThan(width, 55, "Keep main's Chinese value-column width") }
        }
    }

    func testBundleDeliveryNamesUseTheExistingReadPresentationInBothLanguages() {
        Fixtures.withLanguages { _ in
            let display = BrokerApprovalOperationRequest.Display(commandLine: "./deploy.sh", workingDirectory: nil,
                executableBasename: "deploy.sh", environmentVariables: ["TOKEN", "USER"], temporaryFileVariables: ["CERT_FILE"],
                components: [
                    .init(name: "API Token", payloadKind: .text, delivery: .environmentVariable("TOKEN")),
                    .init(name: "User", payloadKind: .text, delivery: .environmentVariable("USER")),
                    .init(name: "Certificate", payloadKind: .file, delivery: .temporaryFile("CERT_FILE")),
                    .init(name: "Local Recovery", payloadKind: .text, delivery: .none),
                ])
            let request = Fixtures.request(.read, name: "Bundle", display: display)
            let details = ApprovalDetailsContent(request: request, credentialName: "Bundle")
            guard case .lines(let lines) = details.rows.last?.value else { return XCTFail("Expected delivery lines") }
            XCTAssertEqual(lines.count, 3)
            XCTAssertEqual(lines.flatMap { $0.text.segments.filter(\.code).map(\.text) }, ["TOKEN", "USER", "CERT_FILE"])
            XCTAssertEqual(lines.map { $0.text.segments.filter { !$0.code }.first?.text }, ["API Token", "User", "Certificate"])
            XCTAssertTrue(lines.allSatisfy(\.wrapsVariables))
            XCTAssertFalse(lines.contains { $0.text.plainText.contains("Bundle") || $0.text.plainText.contains("Local Recovery") })
        }
    }
}
