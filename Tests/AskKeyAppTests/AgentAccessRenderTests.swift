import AppKit
import SwiftUI
import XCTest
@testable import AskKeyAppKit

@MainActor
final class AgentAccessRenderTests: AskKeyAppTestCase {
    func testEveryMarkIsDrawnInTheTextColorOnly() throws {
        for scheme in [ColorScheme.light, .dark] {
            var colors = Set<[Int]>()
            for client in AgentClient.allCases {
                let renderer = ImageRenderer(content: AgentClientLogo(client: client).environment(\.colorScheme, scheme))
                renderer.scale = 2
                let image = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
                XCTAssertEqual(image.pixelsWide, 52)
                XCTAssertEqual(image.colorAt(x: 0, y: 0)?.alphaComponent, 0, "no tile behind \(client.rawValue)")
                var ink = 0
                for x in 0..<image.pixelsWide {
                    for y in 0..<image.pixelsHigh {
                        let pixel = try XCTUnwrap(image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                        guard pixel.alphaComponent > 0.99 else { continue }
                        ink += 1
                        colors.insert([pixel.redComponent, pixel.greenComponent, pixel.blueComponent]
                            .map { Int(($0 * 32).rounded()) })
                    }
                }
                // The thin strokes of the OpenAI mark leave few fully covered pixels.
                XCTAssertGreaterThan(ink, 40, client.rawValue)
            }
            XCTAssertEqual(colors.count, 1, "\(scheme): \(colors)")
        }
    }

    private enum State: String, CaseIterable {
        case page, groups, confirmation, repair, inconclusive, details, ready, noConnected, connected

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
                    if state == .repair {
                        var plan = AgentClientConnector().localPlan(for: .codex)
                        plan.configurationPresent = true
                        plan.backsUpSettings = true
                        sessions[.codex]?.checkedStatus = .needsAttention
                        sessions[.codex]?.plan = plan
                        sessions[.codex]?.attempt.phase = .readyToConfirm
                    }
                    if state == .inconclusive {
                        sessions[.codex]?.attempt.phase = .needsAction
                        sessions[.codex]?.attempt.failure = .timedOut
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
                    if state == .repair || state == .inconclusive { coordinator.explain(.codex) }
                    if state == .details { coordinator.explain(.claudeCode) }
                    let name = "\(language)-\(dark ? "dark" : "light")-\(state.rawValue)"
                    try renderer.render(model, as: name, scrollsToEnd: false, dark: dark)
                    names.insert(name + ".png")
                }
            }
        }
        XCTAssertEqual(names.count, 36)
        XCTAssertTrue(try names.isSubset(of: renderer.renderedFiles()))
    }
}
