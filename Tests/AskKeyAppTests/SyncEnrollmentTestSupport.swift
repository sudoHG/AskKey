import AskKeyDevicesTestSupport
import AskKeyTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// A pairing between the App's device services of two Macs, which share one inbox transport, up to the verified kind 3. What
/// each side's flow does with its result is left to the test. Synthetic values only.
@MainActor
final class SyncTestEnrollment {
    typealias Handler = @MainActor (SyncEnrollmentResult) async throws -> Void

    let member: SyncServicesMac
    let joiner: SyncServicesMac
    let memberSide: SyncEnrollmentPairing
    let joinerSide: SyncEnrollmentPairing
    let link: SyncEnrollmentLink

    /// The member shows its link, and the joining Mac has sent its request. `onConfirmation` is the member's.
    init(_ member: SyncServicesMac, _ joiner: SyncServicesMac, libraryID: SyncID = SyncTestMac.libraryID,
         onConfirmation: @escaping Handler = { _ in }) async throws {
        (self.member, self.joiner) = (member, joiner)
        memberSide = try member.devices.beginSyncPairing()
        try await memberSide.prepare()
        link = try await Self.show(memberSide, member, libraryID: libraryID, onConfirmation: onConfirmation)
        try Self.letItConfirm(joiner)
        joinerSide = try joiner.devices.beginSyncPairing()
        try await joinerSide.prepare()
        try await Self.follow(link, joinerSide, joiner)
    }

    /// The same for a session that the member's own flow has begun.
    init(_ member: SyncServicesMac, _ joiner: SyncServicesMac, memberSide: SyncEnrollmentPairing) async throws {
        guard case .showingLink(let link) = memberSide.phase else { throw DeviceMessengerError.notAwaitingConfirmation }
        (self.member, self.joiner, self.memberSide, self.link) = (member, joiner, memberSide, link)
        try Self.letItConfirm(joiner)
        joinerSide = try joiner.devices.beginSyncPairing()
        try await joinerSide.prepare()
        try await Self.follow(link, joinerSide, joiner)
    }

    /// The services' messenger signs with the approval key only for phone pairing. A joining Mac's confirmation gets its own
    /// consent with that Mac's flow (T12b), so here its key signs without one.
    private static func letItConfirm(_ joiner: SyncServicesMac) throws {
        let devices = joiner.devices!, services = try XCTUnwrap(devices.services)
        services.messenger = devices.makeMessenger(
            identity: PairingAuthorizingIdentity(base: joiner.mac.identity) { _, _ in }, registry: services.registry, inbox: services.inbox,
            clock: joiner.mac.clock, account: services.messengerAccount)
    }

    static func show(_ pairing: SyncEnrollmentPairing, _ member: SyncServicesMac, libraryID: SyncID = SyncTestMac.libraryID,
                     onConfirmation: @escaping Handler = { _ in }) async throws -> SyncEnrollmentLink {
        try await pairing.start { messenger, permit, attempt in
            try await messenger.startSyncEnrollment(libraryID: libraryID, displayName: member.mac.name, permit: permit, attempt: attempt,
                                                    onConfirmation: onConfirmation)
        }
    }

    static func follow(_ link: SyncEnrollmentLink, _ pairing: SyncEnrollmentPairing, _ joiner: SyncServicesMac) async throws {
        try await pairing.start { messenger, permit, attempt in
            try await messenger.joinSyncEnrollment(linkText: link.text, displayName: joiner.mac.name, permit: permit, attempt: attempt)
        }
    }

    /// Both Macs fetch their inboxes until the joining Mac shows code 1 and the member asks for it.
    func exchangeToCodes() async throws -> PairingCode {
        await memberSide.tick()
        await joinerSide.tick()
        await memberSide.tick()
        guard case .enteringJoinerCode = memberSide.phase, case .showingJoinerCode(let code, _, _) = joinerSide.phase else {
            throw DeviceMessengerError.notAwaitingConfirmation
        }
        return code
    }

    /// The person types code 1 on the member and consents to the Mac that it names, through the member's flow if `consenting` is
    /// that. Returns code 2.
    func consent(_ consenting: (() async throws -> Void)? = nil) async throws -> PairingCode {
        let code = try await exchangeToCodes()
        try await memberSide.enterCode(code.formatted)
        if let consenting {
            try await consenting()
        } else {
            try await consentToTheJoiner()
        }
        guard case .showingMemberCode(let code2, _) = memberSide.phase else { throw DeviceMessengerError.notAwaitingConfirmation }
        return code2
    }

    private func consentToTheJoiner() async throws {
        try await memberSide.perform { messenger, _, _ in
            guard let joiner = await messenger.syncEnrollmentJoiner else { throw DeviceMessengerError.codeRequired }
            XCTAssertEqual(joiner.card, self.joiner.mac.card)
            try await messenger.acceptSyncEnrollmentConsent(toAdd: joiner)
        }
    }

    /// The person types code 2 on the joining Mac and confirms. Its kind 3 waits in the member's inbox.
    func confirm(_ consenting: (() async throws -> Void)? = nil) async throws -> SyncEnrollmentResult {
        try await joinerSide.enterCode(try await consent(consenting).formatted)
        let result = try await joinerSide.perform { messenger, _, attempt in
            try await messenger.confirmSyncEnrollment(approvalReason: "synthetic", attempt: attempt)
        }
        guard let sealed = result.sealedConfirmation else { throw DeviceMessengerError.notAwaitingConfirmation }
        try await joinerSide.perform { messenger, permit, _ in
            try await messenger.submitSyncEnrollmentConfirmation(sealed, permit: permit)
        }
        joinerSide.finish()
        return result
    }
}

extension SyncEnrollment {
    /// What the member stores first.
    static func appending(_ result: SyncEnrollmentResult) -> SyncEnrollment {
        SyncEnrollment(result, state: .appending(.init(confirmation: result.confirmation.bytes, headID: .random())))
    }
}

/// Macs with an identity each, whose device services share one inbox transport.
@MainActor
class SyncEnrollmentTestCase: SyncServicesTestCase {
    /// In no library.
    func idle(_ name: String) async throws -> SyncServicesMac {
        let mac = try mac(name)
        try mac.storeIdentity()
        let services = services(on: mac)
        await services.launch()
        return services
    }

    func assertRefused<T>(_ expected: SyncEnrollmentRefusal, _ message: String = "", line: UInt = #line,
                          _ body: () async throws -> T) async {
        do {
            _ = try await body()
            XCTFail("expected \(expected): \(message)", line: line)
        } catch { XCTAssertEqual(error as? SyncEnrollmentRefusal, expected, message, line: line) }
    }

    /// Nothing of the session is left on this Mac, and another one can begin. Both Macs run in this process, so the other
    /// one's session, while it is open, holds the idle expiry of both.
    func assertItIsOver(_ pairing: SyncEnrollmentPairing, _ reason: PairingEndReason?, on services: SyncServicesMac,
                        _ message: String = "", heldElsewhere: Bool = false, line: UInt = #line) async {
        XCTAssertFalse(pairing.isOpen, message, line: line)
        if let reason { XCTAssertEqual(pairing.phase, .ended(reason), message, line: line) }
        XCTAssertNil(services.devices.syncPairing, message, line: line)
        XCTAssertEqual(SessionPolicy.isIdleExpiryHeld, heldElsewhere, message, line: line)
        await assertThrows(DeviceMessengerError.sessionEnded, line: line) { try await pairing.enterCode("123456") }
    }
}
