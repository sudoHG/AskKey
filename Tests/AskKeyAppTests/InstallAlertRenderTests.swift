import AppKit
import XCTest
@testable import AskKeyAppKit

@MainActor
final class InstallAlertRenderTests: XCTestCase {
    func testInstallAlertsInBothLanguages() throws {
        _ = NSApplication.shared
        let previous = AppLanguage.current
        defer { AppLanguage.current = previous }
        let directory = ProcessInfo.processInfo.environment["REMOTE_APPROVAL_RENDER_DIRECTORY"].map {
            URL(fileURLWithPath: $0, isDirectory: true).appendingPathComponent("install-offer", isDirectory: true)
        }
        if let directory {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let warning = "Ask Key will quit first. Requests in progress will end."
        let cases: [(InstallOffer.Alert, String, [String])] = [
            (.install, "Install Ask Key in Applications?", ["Install", "Quit"]),
            (.update, "Update Ask Key in Applications?", ["Update", "Quit"]),
            (.updateRunning, "Update Ask Key in Applications?", ["Update", "Quit"]),
            (.openFromApplications, "Open Ask Key from Applications.", ["Quit"]),
            (.differentApp, "\"Ask Key.app\" in Applications is a different app. Move it away, then try again.", ["Quit"]),
            (.stillRunning, "Quit Ask Key, then try again.", ["Quit"]),
            (.failed, "Ask Key could not be installed. Drag it to Applications instead.", ["Quit"]),
        ]
        for language in ["en", "zh-Hans"] {
            AppLanguage.current = language
            for (kind, message, buttons) in cases {
                let detail = kind == .updateRunning ? [warning] : []
                for key in [message] + detail + buttons {
                    XCTAssertTrue(AppLanguage.containsKey(key, language: language), key)
                    XCTAssertTrue(AppLanguage.containsKey(key, language: "qps-ploc"), key)
                    if language == "zh-Hans" { XCTAssertNotEqual(appLocalized(key), key) }
                }
                let alert = kind.makeAlert()
                XCTAssertEqual(alert.messageText, appLocalized(message))
                XCTAssertEqual(alert.informativeText, kind == .updateRunning ? appLocalized(warning) : "")
                XCTAssertEqual(alert.buttons.map(\.title), buttons.map { appLocalized($0) })
                alert.window.appearance = NSAppearance(named: .aqua)
                alert.layout()
                XCTAssertFalse(alert.window.isVisible)
                let view = try XCTUnwrap(alert.window.contentView)
                let bitmap = try RemoteApprovalRenderTests.render(view)
                let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                XCTAssertGreaterThan(png.count, 5_000, "\(kind) in \(language)")
                if let directory {
                    try png.write(to: directory.appendingPathComponent("\(kind)-\(language).png"), options: .atomic)
                }
            }
        }
    }
}
