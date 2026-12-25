import AppKit
import CoreServices
import LocalAuthentication
import SwiftUI
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyVault

@MainActor
final class AppLanguageCatalogTests: AppLanguageExperienceTestSupport {
    func testPopoverQuitEntryUsesStandardTerminationAndLocalizedCopy() throws {
        let source = try String(
            contentsOf: repoRoot().appendingPathComponent("Sources/AskKeyAppKit/Views/VaultPopover.swift"),
            encoding: .utf8
        )
        let quitEntry = #"Divider\(\)\.padding\(\.horizontal, 10\)\s*checkForUpdatesEntry\s*"#
            + #"menuEntry\(appLocalized\("Quit Ask Key"\), systemImage: "power"\) \{\s*"#
            + #"closePopover\(\)\s*NSApp\.terminate\(nil\)\s*\}\s*"#
            + #"\.accessibilityIdentifier\("menubar-quit"\)"#
        XCTAssertNotNil(source.range(of: quitEntry, options: .regularExpression))
        XCTAssertEqual(AppLanguage.localized("Quit Ask Key", language: "en"), "Quit Ask Key")
        XCTAssertEqual(AppLanguage.localized("Quit Ask Key", language: "zh-Hans"), "退出请旨")
    }

    func testManagementAuthenticationCopyMatchesTheSelectedLanguage() {
        XCTAssertEqual(
            AppLanguage.localized(CredentialManagementCopy.manageReason, language: "en"),
            "Confirm credential management"
        )
        XCTAssertEqual(
            AppLanguage.localized(CredentialManagementCopy.manageReason, language: "zh-Hans"),
            "请确认以管理凭证"
        )
        XCTAssertEqual(
            AppLanguage.localized(
                VaultError.managementAuthenticationRequired.localizedDescription,
                language: "zh-Hans"
            ),
            "需要确认后才能继续管理凭证。"
        )
        let waits = VaultError.credentialSyncDecisionPending.localizedDescription
        XCTAssertEqual(AppLanguage.table(language: "zh-Hans")[waits], "请先处理此凭证的同步冲突或待定更改。")
        XCTAssertEqual(AppLanguage.table(language: "en")[waits], waits)
        XCTAssertEqual(
            AppLanguage.localized("System authentication failed.", language: "zh-Hans"),
            "系统验证失败。"
        )
        let chineseReasons = [
            CredentialManagementCopy.revealReason: "确认查看凭证值",
            CredentialManagementCopy.pauseReason: "确认暂停 Agent 访问",
            CredentialManagementCopy.resumeReason: "确认恢复 Agent 访问",
            "Clear Ask Key access records": "确认清除请旨访问记录",
            "Erase the local Ask Key vault": "确认抹除请旨本机凭证库",
            "View the frozen file submitted for approval": "确认查看待批准的冻结文件内容",
            "Disable system authentication for read approvals": "关闭批准读取的系统验证",
        ]
        for (reason, expected) in chineseReasons {
            XCTAssertEqual(AppLanguage.localized(reason, language: "zh-Hans"), expected)
        }

        let approvalReasons: [(String, String)] = [
            (
                ManagementAuthenticationAction.approveRead.reasonKey,
                "授权 AI 助手使用所选凭证"
            ),
            (
                ManagementAuthenticationAction.approveWrite.reasonKey,
                "授权 AI 助手修改所选凭证"
            ),
        ]
        for (reasonKey, chineseReason) in approvalReasons {
            XCTAssertEqual(
                AppLanguage.table(language: "zh-Hans")[reasonKey],
                chineseReason
            )
            XCTAssertEqual(
                ManagementAuthenticationPresentation(
                    reasonKey: reasonKey,
                    language: "zh-Hans"
                ).reason,
                chineseReason
            )
            XCTAssertEqual(
                ManagementAuthenticationPresentation(
                    reasonKey: reasonKey,
                    language: "en"
                ).reason,
                reasonKey
            )
        }
    }

    /// Devices wording (#288): "配对码" is only the six digits the iPhone
    /// shows, the scanned image is always "二维码", and the iPhone app's terms
    /// are reused.
    func testDevicesCopyUsesTheGlossaryTermsInChinese() {
        let chinese = AppLanguage.table(language: "zh-Hans")
        let english = AppLanguage.table(language: "en")
        XCTAssertEqual(chinese["Not reached yet"], "还没联系上")
        XCTAssertEqual(chinese["Devices"], "设备")
        XCTAssertEqual(chinese["Pair a Device…"], "配对设备…")
        XCTAssertEqual(chinese["Pairing code"], "配对码")
        XCTAssertEqual(chinese["Test Delivery"], "测试送达")
        XCTAssertEqual(chinese["push.message.title"], "请旨")
        XCTAssertEqual(english["push.message.title"], "Ask Key")
        XCTAssertEqual(chinese["push.message.body"], "一台已配对的设备发来一条消息。")
        XCTAssertEqual(english["push.message.body"], "A paired device sent a message.")
        // The pairing sheet's copy was cut to one line per step (#304); New QR
        // Code counts too.
        let qrEntries = english.filter { $0.value.localizedCaseInsensitiveContains("QR code") }
        XCTAssertGreaterThanOrEqual(qrEntries.count, 5)
        for (key, value) in qrEntries {
            let translation = chinese[key] ?? ""
            XCTAssertTrue(translation.contains("二维码"), "\(value) → \(translation)")
            if !value.lowercased().contains("code didn't match") {
                XCTAssertFalse(translation.contains("配对码"), "the QR code is never a pairing code: \(translation)")
            }
        }
    }

    func testDeviceKeychainConflictsAreTranslated() {
        let previous = AppLanguage.current
        defer { AppLanguage.current = previous }
        for kind in [AppKeychainItemKind.deviceMessageKey, .deviceAgreementKey, .deviceApprovalKey, .pairedDevices] {
            let error = AppKeyStoreError.conflictingItem(kind)
            AppLanguage.current = "en"
            XCTAssertEqual(UserFacingCopy.message(for: error), kind.conflictMessage)
            AppLanguage.current = "zh-Hans"
            let chinese = UserFacingCopy.message(for: error)
            XCTAssertNotEqual(chinese, kind.conflictMessage)
            XCTAssertTrue(chinese.contains("钥匙串访问"))
            XCTAssertTrue(chinese.contains("login.keychain-db"))
            XCTAssertTrue(chinese.contains("请勿移除 vault-key 项目"))
        }
    }

    func testBackupPromptsAndRenameSuffixFollowTheSelectedLanguage() {
        let prompts: [(ManagementAuthenticationAction, String)] = [
            (.exportBackup, "确认将全部凭证导出为备份文件"),
            (.importBackup, "确认从备份文件导入凭证"),
            (.mergeCredentials, "确认合并这台 Mac 的凭证"),
        ]
        for (action, chinese) in prompts {
            XCTAssertTrue(ManagementAuthenticationSubprocess.accepts(reasonKey: action.reasonKey, argumentCount: 0))
            XCTAssertEqual(ManagementAuthenticationPresentation(reasonKey: action.reasonKey, language: "zh-Hans").reason,
                           chinese)
            XCTAssertEqual(ManagementAuthenticationPresentation(reasonKey: action.reasonKey, language: "en").reason,
                           action.reasonKey)
        }
        XCTAssertEqual(ManagementAuthenticationAction.exportBackup.reasonKey, CredentialManagementCopy.exportBackupReason)
        XCTAssertEqual(ManagementAuthenticationAction.importBackup.reasonKey, CredentialManagementCopy.importBackupReason)
        XCTAssertEqual(ManagementAuthenticationAction.mergeCredentials.reasonKey, SyncMergeCopy.reason)
        let suffix = VaultViewModel.backupRenameSuffix(language: "zh-Hans")
        XCTAssertEqual(suffix(1), "（来自备份）")
        XCTAssertEqual(suffix(2), "（来自备份 2）")
        let previous = AppLanguage.current
        defer { AppLanguage.current = previous }
        AppLanguage.current = "zh-Hans"
        XCTAssertEqual(BackupImportCopy.additionSummary(added: 2, renamed: 1), "2 个凭证（其中 1 个改名）")
        XCTAssertEqual(BackupImportCopy.additionSummary(added: 2, renamed: 0), "2 个凭证")
        XCTAssertEqual(VaultViewModel.backupFileMessage(for: BackupRecoveryKeyError.malformed),
                       "恢复密钥不完整或有输错的字符。请逐组核对后重试。")
        XCTAssertEqual(VaultViewModel.backupFileMessage(for: BackupRecoveryKeyError.checksumMismatch),
                       "恢复密钥不完整或有输错的字符。请逐组核对后重试。")
        XCTAssertEqual(AppLanguage.localized("Restore from Backup…", language: "zh-Hans"), "从备份恢复…")
    }

    func testThePromptThatAddsAMacFollowsTheSelectedLanguage() {
        let key = ManagementAuthenticationAction.addSyncMac.reasonKey
        XCTAssertTrue(ManagementAuthenticationSubprocess.accepts(reasonKey: key, argumentCount: 0))
        XCTAssertEqual(ManagementAuthenticationPresentation(reasonKey: key, language: "en").reason, "add a Mac to sync")
        XCTAssertEqual(ManagementAuthenticationPresentation(reasonKey: key, language: "zh-Hans").reason, "将一台 Mac 添加到同步")
    }

    func testBundleDisplayNameMatchesBrandInBothLanguages() throws {
        let resources = repoRoot().appendingPathComponent("Sources/AskKeyAppKit/Resources")
        let english = NSDictionary(
            contentsOf: resources.appendingPathComponent("en.lproj/InfoPlist.strings")
        ) as? [String: String]
        let chinese = NSDictionary(
            contentsOf: resources.appendingPathComponent("zh-Hans.lproj/InfoPlist.strings")
        ) as? [String: String]

        XCTAssertEqual(english?["CFBundleDisplayName"], "Ask Key")
        XCTAssertEqual(english?["CFBundleName"], "Ask Key")
        XCTAssertEqual(chinese?["CFBundleDisplayName"], "请旨")
        XCTAssertEqual(chinese?["CFBundleName"], "请旨")
        // The system's camera prompt (#512). The English sentence is in the Info.plist itself.
        XCTAssertEqual(chinese?["NSCameraUsageDescription"], "请旨仅用相机扫描同步二维码。")
    }

    /// The scanner of a sync link brings no sentence of its own (#512).
    func testTheScannerSpeaksInExistingWords() {
        let words = ["Scan QR Code…": "扫描二维码…", "Back": "返回", "This isn't a sync link.": "这不是同步链接。",
                     "That didn't work. Try again.": "操作没有完成，请重试。"]
        for (key, chinese) in words {
            XCTAssertEqual(AppLanguage.localized(key, language: "en"), key)
            XCTAssertEqual(AppLanguage.localized(key, language: "zh-Hans"), chinese)
        }
    }

    func testCatalogCoversBrandOnboardingLoginWarningNotificationsAndMenus() {
        for key in AppLanguage.requiredKeys {
            let english = AppLanguage.localized(key, language: "en")
            let chinese = AppLanguage.localized(key, language: "zh-Hans")
            XCTAssertFalse(english.isEmpty, "missing English value for \(key)")
            XCTAssertFalse(chinese.isEmpty, "missing Chinese value for \(key)")
            let keepEnglish = Set(["Codex", "Cursor", "Grok CLI", "English"])
            if !keepEnglish.contains(key) {
                XCTAssertNotEqual(chinese, key, "Chinese catalog still falls back to the English key \(key)")
            }
        }
        XCTAssertEqual(AppLanguage.localized("AskKey", language: "en"), "Ask Key")
        XCTAssertEqual(AppLanguage.localized("AskKey", language: "zh-Hans"), "请旨")
        XCTAssertFalse(AppLanguage.localized("Ask Key", language: "en").contains("AskKey"))
        XCTAssertFalse(AppLanguage.localized("Ask Key", language: "zh-Hans").contains("AskKey"))
        XCTAssertFalse(AppLanguage.localized("Quit Ask Key", language: "zh-Hans").contains("AskKey"))
        XCTAssertTrue(
            AppLanguage.localized(
                "CLI and MCP cannot obtain credentials while Ask Key is not running.",
                language: "zh-Hans"
            ).contains("请旨未运行")
        )
    }

    func testKeyUIDoesNotHardcodeTechnicalBrandOrSkipRequiredCopy() throws {
        let root = repoRoot()
        let files = [
            "Sources/AskKeyAppKit/AskKeyApp.swift",
            "Sources/AskKeyAppKit/Views/CredentialManagementView.swift",
            "Sources/AskKeyAppKit/Views/VaultPopover.swift",
            "Sources/AskKeyAppKit/Views/SettingsView.swift",
            "Sources/AskKeyAppKit/Views/FirstRunOnboardingView.swift",
        ]
        for relative in files {
            let source = try CredentialManagementSource.read(from: root, relative: relative)
            XCTAssertFalse(source.contains("Text(\"AskKey\")"), "\(relative) still uses technical AskKey as brand")
            XCTAssertFalse(source.contains("Window(\"AskKey\""), "\(relative) still titles the window AskKey")
            XCTAssertFalse(source.contains("Welcome to AskKey"), "\(relative) still greets with AskKey")
            XCTAssertFalse(source.contains("Quit AskKey"), "\(relative) still quits AskKey")
            XCTAssertFalse(source.contains("keep it in AskKey"), "\(relative) still mixes the technical name into UI copy")
        }

        let onboarding = try String(
            contentsOf: root.appendingPathComponent("Sources/AskKeyAppKit/Views/FirstRunOnboardingView.swift"),
            encoding: .utf8
        )
        for needle in [
            "WorkspaceVisualContract.welcomeCopy",
            "WelcomeStepsPresentation",
            "Launch at login. Agents get no credentials while Ask Key is off.",
            "Connect an Agent",
            "Later",
        ] {
            XCTAssertTrue(onboarding.contains(needle), "onboarding is missing \(needle)")
        }
        for removed in ["Start Using", "Create First Credential", "unlock management"] {
            XCTAssertFalse(onboarding.contains(removed), "onboarding still contains \(removed)")
        }

        let settings = try CredentialManagementSource.read(
            from: root,
            relative: "Sources/AskKeyAppKit/Views/CredentialManagementView.swift"
        )
        XCTAssertTrue(settings.contains("Language"))
        XCTAssertTrue(settings.contains("zh-Hans"))
        XCTAssertTrue(settings.contains("Launch at Login"))
        XCTAssertTrue(settings.contains("Timed Allow"))
        let language = try String(
            contentsOf: root.appendingPathComponent("Sources/AskKeyAppKit/AppLanguage.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(language.contains("Follow System"))
        XCTAssertTrue(language.contains("publishedModes"))

        let manager = try String(
            contentsOf: root.appendingPathComponent("Sources/AskKeyAppKit/Views/SettingsView.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(manager.contains("onboardingRoute = .fileImport"))
        XCTAssertTrue(manager.contains("FrozenTemplateChooserPage"))
    }

    func testOnboardingCopyHasNoSecretsAndTechnicalIdentifiersStayUntranslated() {
        let chinese = AppLanguage.table(language: "zh-Hans")
        for (key, value) in chinese {
            XCTAssertFalse(value.contains("sk-"), "catalog leaked a secret-like token in \(key)")
            XCTAssertFalse(value.contains("AKIA"), "catalog leaked a secret-like token in \(key)")
            XCTAssertFalse(value.contains("-----BEGIN"), "catalog leaked a private key in \(key)")
        }
        XCTAssertEqual(AppLanguage.technicalName, "AskKey")
        XCTAssertEqual(AppLanguage.technicalCommand, "askkey")
        XCTAssertEqual(chinese["Codex"], "Codex")
        XCTAssertEqual(chinese["Cursor"], "Cursor")
        XCTAssertEqual(chinese["Grok CLI"], "Grok CLI")
    }
}
