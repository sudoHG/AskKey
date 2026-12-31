import AppKit
import SwiftUI
import XCTest
@testable import AskKeyAppKit

@MainActor
final class AgentAccessRenderTests: AskKeyAppTestCase {
    func testEveryTileDrawsItsProductMark() throws {
        for client in AgentClient.allCases {
            let renderer = ImageRenderer(content: AgentClientLogo(client: client).environment(\.colorScheme, .dark))
            let image = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
            XCTAssertEqual(image.pixelsWide, 34)
            var ink = 0
            for x in 6..<28 {
                for y in 6..<28 {
                    let pixel = try XCTUnwrap(image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                    if min(pixel.redComponent, pixel.greenComponent, pixel.blueComponent) < 0.8 { ink += 1 }
                }
            }
            XCTAssertGreaterThan(ink, 30, client.rawValue)
        }
    }

    private enum State: String, CaseIterable {
        case page, groups, confirmation, details, ready, noConnected, connected

        func status(_ client: AgentClient) -> AgentAccessStatus {
            switch self {
            case .ready: return .notConnected
            case .connected: return .connected
            case .noConnected:
                if client == .codex { return .needsAttention }
                return client == .grok || client == .opencode ? .notFound : .notConnected
            case .groups:
                switch client {
                case .grok: return .needsAttention
                case .claudeCode, .codex: return .connected
                case .copilot: return .notConnected
                default: return .notFound
                }
            default:
                switch client {
                case .claudeCode, .codex, .cursor: return .connected
                case .copilot, .antigravity: return .notConnected
                case .grok, .opencode: return .notFound
                }
            }
        }
    }

    func testAgentAccessAtDefaultWindowSize() throws {
        let renderer = try AgentAccessRenderer(folder: "agent-access")
        let previous = AppLanguage.current
        defer {
            renderer.cleanUp()
            AppLanguage.current = previous
        }
        var names = Set<String>()
        for language in ["en", "zh-Hans"] {
            for dark in [false, true] {
                for state in State.allCases {
                    let model = try renderer.model(language: language, client: .codex, report: nil, in: self)
                    defer { model.close() }
                    var sessions: [AgentClient: AgentClientOnboardingSession] = [:]
                    for client in AgentClient.allCases {
                        var session = AgentClientOnboardingSession.idle
                        session.settings = AgentSettingsLook(status: state.status(client))
                        sessions[client] = session
                    }
                    if state == .confirmation {
                        var plan = AgentClientConnector().localPlan(for: .copilot)
                        plan.backsUpSettings = true
                        sessions[.copilot]?.plan = plan
                        sessions[.copilot]?.attempt.phase = .readyToConfirm
                    }
                    let coordinator = AgentOnboardingCoordinator(initialSessions: sessions)
                    model.vault.onboarding = coordinator
                    if state == .confirmation { coordinator.explain(.copilot) }
                    if state == .details { coordinator.explain(.claudeCode) }
                    let name = "\(language)-\(dark ? "dark" : "light")-\(state.rawValue)"
                    try renderer.render(model, as: name, scrollsToEnd: false, dark: dark)
                    names.insert(name + ".png")
                }
            }
        }
        XCTAssertEqual(names.count, 28)
        XCTAssertTrue(try names.isSubset(of: renderer.renderedFiles()))
    }
}
