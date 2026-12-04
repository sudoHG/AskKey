import AskKeyDevices
import XCTest
@testable import AskKeyiOSKit

/// Pairing links (#304, ADR 0013 → iPhone app): the Mac's QR code is a
/// universal link, and opening one never pairs by itself.
@MainActor
final class PairingLinkTests: XCTestCase {
    private var world: TestWorld!

    override func setUp() async throws {
        world = TestWorld()
    }

    override func tearDown() async throws {
        world = nil
    }

    /// The link a Mac's QR code holds, as the system hands it over.
    private func link(_ peer: MacPeer? = nil) async throws -> URL {
        let peer = peer ?? world.primaryMac
        let qr = try await peer.messenger.startPairing(displayName: peer.name)
        return try XCTUnwrap(URL(string: qr.text))
    }

    private func requestsSent() throws -> Int {
        world.cloud.sent(.pairingRequest, from: try world.phone.deviceID).count
    }

    private func table(_ language: String) throws -> [String: String] {
        let url = try XCTUnwrap(Bundle.kit.url(forResource: "Localizable", withExtension: "strings",
                                               subdirectory: nil, localization: language))
        return try XCTUnwrap(NSDictionary(contentsOf: url) as? [String: String])
    }

    // MARK: Confirmation

    func testALinkShowsTheConfirmationAndSendsNothingUntilContinue() async throws {
        await world.setUpPhone()
        let url = try await link()
        world.model.openPairingLink(url)
        let flow = try XCTUnwrap(world.model.pairing)
        XCTAssertEqual(flow.stage, .confirmingLink)
        XCTAssertFalse(flow.isSessionOpen, "the sheet can be swiped away")
        XCTAssertEqual(try requestsSent(), 0, "nothing is sent before Continue")
        XCTAssertFalse(String(describing: flow.stage).contains(try XCTUnwrap(url.fragment)))

        await flow.continueWithLink()
        XCTAssertEqual(flow.stage, .waitingForCode, "Continue does what a scan does")
        XCTAssertEqual(try requestsSent(), 1)
        _ = try await world.mac.poll()
        await flow.refresh()
        guard case .code(let display) = flow.stage else { return XCTFail("expected the code, got \(flow.stage)") }
        XCTAssertEqual(display.macName, TestWorld.macName)
    }

    func testCancelOnTheConfirmationSendsNothing() async throws {
        await world.setUpPhone()
        world.model.openPairingLink(try await link())
        XCTAssertEqual(world.model.pairing?.stage, .confirmingLink)
        await world.model.closePairingAndWait()
        XCTAssertNil(world.model.pairing)
        XCTAssertEqual(try requestsSent(), 0)
        XCTAssertTrue(world.cloud.sent(.pairingWithdrawal, from: try world.phone.deviceID).isEmpty)
        guard case .showingQRCode? = await world.mac.pairingPhase else { return XCTFail("the Mac heard nothing") }
    }

    func testContinueChecksTheExpiryLikeAScan() async throws {
        await world.setUpPhone()
        world.model.openPairingLink(try await link())
        let flow = try XCTUnwrap(world.model.pairing)
        world.clock.advance(by: 5 * 60)
        await flow.continueWithLink()
        XCTAssertEqual(flow.stage, .linkProblem(.expired))
        XCTAssertEqual(try requestsSent(), 0)
    }

    func testIdleConfirmationForgetsTheLinkAtItsQRDeadline() async throws {
        await world.setUpPhone()
        let url = try await link()
        world.clock.advance(by: 299)
        world.model.openPairingLink(url)
        let flow = try XCTUnwrap(world.model.pairing)
        await Task.yield()
        XCTAssertTrue(flow.showsLink(url.absoluteString))
        world.clock.advance(by: 1)
        let timeout = ContinuousClock.now + .seconds(2)
        while flow.stage == .confirmingLink, .now < timeout { await Task.yield() }
        XCTAssertEqual(flow.stage, .linkProblem(.expired))
        XCTAssertFalse(flow.showsLink(url.absoluteString))
        await flow.continueWithLink()
        XCTAssertEqual(try requestsSent(), 0)
    }

    /// A link that does not decode, or whose code has expired, gets the
    /// scanner's explanation without a confirmation.
    func testALinkThatDoesNotDecodeOrHasExpiredShowsTheScannersExplanation() async throws {
        await world.setUpPhone()
        world.model.openPairingLink(try XCTUnwrap(URL(string: PairingQRPayload.prefix + "damaged")))
        let flow = try XCTUnwrap(world.model.pairing)
        XCTAssertEqual(flow.stage, .linkProblem(.invalid))

        world.model.openPairingLink(try XCTUnwrap(URL(string: "https://askkey.sudohg.com/pair")))
        XCTAssertEqual(flow.stage, .linkProblem(.notAPairingCode))
        world.model.openPairingLink(try XCTUnwrap(URL(string: "http://askkey.sudohg.com/pair#AAAA")))
        XCTAssertEqual(flow.stage, .linkProblem(.notAPairingCode))

        let expired = try await link()
        world.clock.advance(by: 5 * 60 + 1)
        world.model.openPairingLink(expired)
        XCTAssertEqual(flow.stage, .linkProblem(.expired))
        XCTAssertTrue(world.model.pairing === flow)
        XCTAssertEqual(try requestsSent(), 0)
    }

    // MARK: Before the app is set up

    func testALinkOpenedBeforeSetUpWaitsInMemoryAndShowsAfterTheWelcome() async throws {
        await world.model.start()
        XCTAssertEqual(world.model.stage, .welcome)
        world.model.openPairingLink(try await link())
        XCTAssertNil(world.model.pairing, "nothing shows over the welcome screen")
        XCTAssertNotNil(world.model.heldPairingLink)

        // Memory only: another process of the app knows nothing of it.
        let other = AppModel(environment: world.environment)
        XCTAssertNil(other.heldPairingLink)

        await world.model.runWelcomeChecks()
        XCTAssertEqual(world.model.stage, .ready)
        XCTAssertEqual(world.model.pairing?.stage, .confirmingLink)
        XCTAssertNil(world.model.heldPairingLink)
        XCTAssertEqual(try requestsSent(), 0)
    }

    func testAHeldLinkThatExpiredDuringTheWelcomeShowsTheExpiredExplanation() async throws {
        await world.model.start()
        world.model.openPairingLink(try await link())
        world.clock.advance(by: 5 * 60 + 1)
        await world.model.runWelcomeChecks()
        XCTAssertEqual(world.model.stage, .ready)
        XCTAssertEqual(world.model.pairing?.stage, .linkProblem(.expired))
    }

    func testALinkThatLaunchesTheAppShowsOnceTheIdentityIsRestored() async throws {
        await world.setUpPhone()
        let launched = AppModel(environment: world.environment)
        XCTAssertEqual(launched.stage, .starting)
        launched.openPairingLink(try await link())
        XCTAssertNil(launched.pairing)
        await launched.start()
        XCTAssertEqual(launched.stage, .ready)
        XCTAssertEqual(launched.pairing?.stage, .confirmingLink)
    }

    func testALinkOpenedOnTheResetScreenShowsAfterTheResetAndTheWelcome() async throws {
        await world.setUpPhone()
        world.identities.restoringError = .unusable
        let launched = AppModel(environment: world.environment)
        await launched.start()
        XCTAssertEqual(launched.stage, .unusableIdentity)
        launched.openPairingLink(try await link())
        XCTAssertNil(launched.pairing)
        await launched.resetIdentity()
        XCTAssertEqual(launched.stage, .welcome)
        XCTAssertNil(launched.pairing)
        world.identities.restoringError = nil
        await launched.runWelcomeChecks()
        XCTAssertEqual(launched.stage, .ready)
        XCTAssertEqual(launched.pairing?.stage, .confirmingLink)
    }

    // MARK: An open pairing session

    func testALinkIsRefusedWhileAPairingSessionIsOpen() async throws {
        await world.setUpPhone()
        let flow = try await world.scanMacCode()
        XCTAssertEqual(flow.stage, .waitingForCode)
        let office = world.makeMac(name: "Office Mac")
        world.model.openPairingLink(try await link(office))
        XCTAssertTrue(world.model.pairing === flow)
        XCTAssertEqual(flow.stage, .waitingForCode, "the open pairing goes on")
        XCTAssertTrue(flow.linkRefused)
        XCTAssertNil(world.model.heldPairingLink, "a refused link is dropped, not kept for later")
        XCTAssertEqual(try requestsSent(), 1, "nothing is sent for the link")
        flow.dismissLinkRefusal()
        XCTAssertFalse(flow.linkRefused)

        _ = try await world.mac.poll()
        await flow.refresh()
        guard case .code = flow.stage else { return XCTFail("expected the code, got \(flow.stage)") }
        world.model.openPairingLink(try await link(office))
        XCTAssertTrue(flow.linkRefused)
        guard case .code = flow.stage else { return XCTFail("the code stays, got \(flow.stage)") }
        _ = try await office.messenger.poll()
        guard case .showingQRCode? = await office.messenger.pairingPhase else { return XCTFail("the other Mac heard nothing") }
    }

    // MARK: Taking a screen's place

    func testALinkTakesThePlaceOfTheScannerOrAFinishedPairing() async throws {
        await world.setUpPhone()
        world.model.startPairing()
        let flow = try XCTUnwrap(world.model.pairing)
        XCTAssertEqual(flow.stage, .scanning)
        world.model.openPairingLink(try await link())
        XCTAssertTrue(world.model.pairing === flow)
        XCTAssertEqual(flow.stage, .confirmingLink)

        // Finish that pairing and leave its result on screen.
        await flow.continueWithLink()
        _ = try await world.mac.poll()
        await flow.refresh()
        guard case .code(let display) = flow.stage else { return XCTFail("expected the code, got \(flow.stage)") }
        _ = try await world.mac.poll()
        try await world.mac.enterPairingCode(display.digits)
        try await world.mac.confirmPairing(approvalReason: "Pair")
        await flow.confirm()
        await flow.refresh()
        XCTAssertEqual(flow.stage, .paired(macName: TestWorld.macName))
        let generation = flow.runGeneration

        let office = world.makeMac(name: "Office Mac")
        world.model.openPairingLink(try await link(office))
        XCTAssertTrue(world.model.pairing === flow)
        XCTAssertEqual(flow.stage, .confirmingLink)
        XCTAssertGreaterThan(flow.runGeneration, generation, "the screen polls again")
        await flow.continueWithLink()
        XCTAssertEqual(flow.stage, .waitingForCode)
        _ = try await office.messenger.poll()
        await flow.refresh()
        guard case .code(let second) = flow.stage else { return XCTFail("expected the code, got \(flow.stage)") }
        XCTAssertEqual(second.macName, "Office Mac")
    }

    func testTheSameLinkDeliveredTwiceShowsOnceAndANewerLinkReplacesIt() async throws {
        await world.setUpPhone()
        let first = try await link()
        world.model.openPairingLink(first)
        let flow = try XCTUnwrap(world.model.pairing)
        world.model.openPairingLink(first)
        XCTAssertTrue(world.model.pairing === flow)
        XCTAssertEqual(flow.stage, .confirmingLink)

        let office = world.makeMac(name: "Office Mac")
        world.model.openPairingLink(try await link(office))
        XCTAssertEqual(flow.stage, .confirmingLink)
        await flow.continueWithLink()
        _ = try await office.messenger.poll()
        guard case .waitingForResponder? = await office.messenger.pairingPhase else {
            return XCTFail("the newer link's Mac got the request")
        }
        _ = try await world.mac.poll()
        guard case .showingQRCode? = await world.mac.pairingPhase else { return XCTFail("the first Mac got nothing") }
    }

    // MARK: A request's page

    func testALinkClosesAnOpenRequestPageAfterAFaceIDPromptEnds() async throws {
        await world.setUpPhone()
        try await world.pair()
        let sealed = try await world.sendRequest()
        await world.model.processInbox()
        let name = sealed.sealed.messageID.text
        world.model.open(name)
        world.model.isAuthenticating = true

        let office = world.makeMac(name: "Office Mac")
        world.model.openPairingLink(try await link(office))
        XCTAssertEqual(world.model.openedRequest, OpenedRequest(id: name), "the page stays while Face ID runs")
        XCTAssertNil(world.model.pairing)

        world.model.isAuthenticating = false
        XCTAssertNil(world.model.openedRequest, "the page closes once the prompt ends")
        XCTAssertNil(world.model.pairing, "the confirmation waits until the page has closed")
        XCTAssertEqual(world.model.requests.map(\.id), [name], "the request stays in Requests")

        world.model.requestPageDismissed()
        XCTAssertEqual(world.model.pairing?.stage, .confirmingLink)
        XCTAssertNil(world.model.heldPairingLink)
    }

    func testALinkClosesAnOpenRequestPageWithoutAPrompt() async throws {
        await world.setUpPhone()
        try await world.pair()
        let sealed = try await world.sendRequest()
        await world.model.processInbox()
        world.model.open(sealed.sealed.messageID.text)
        world.model.openPairingLink(try await link(world.makeMac(name: "Office Mac")))
        XCTAssertNil(world.model.openedRequest)
        // No dismissal callback: the fallback still shows it.
        try await Task.sleep(nanoseconds: UInt64((AppModel.linkPresentationFallback + 0.5) * 1_000_000_000))
        XCTAssertEqual(world.model.pairing?.stage, .confirmingLink)
    }

    // MARK: Scanner and strings

    func testTheScannerAcceptsThePairingLinkWithoutAConfirmation() async throws {
        await world.setUpPhone()
        let flow = try await world.scanMacCode()
        XCTAssertEqual(flow.stage, .waitingForCode, "no confirmation after the in-app scanner")
        XCTAssertEqual(try requestsSent(), 1)

        await world.model.closePairingAndWait()
        world.model.startPairing()
        let scanner = try XCTUnwrap(world.model.pairing)
        let url = try await link(world.makeMac(name: "Office Mac"))
        // The text prefix before #304, built in parts so the retired identifier appears nowhere.
        let oldPrefix = ["ASKKEY", "PAIR1:"].joined(separator: "-")
        await scanner.handleScanned(oldPrefix + (try XCTUnwrap(url.fragment)))
        XCTAssertEqual(scanner.scanProblem, .notAPairingCode, "the old text is no longer accepted")
        XCTAssertEqual(scanner.stage, .scanning)
    }

    /// The maintainer's one-line copy (#304): the confirmation repeats only
    /// the scanner's instruction, and each link page says one short thing.
    func testTheLinkScreensSayOneShortLine() throws {
        let english = try table("en")
        let chinese = try table("zh-Hans")
        let expected: [String: String] = [
            "pairing.link.title": "Pair with a Mac?",
            "scanner.instruction": "Only scan the QR code shown on your own Mac.",
            "pairing.link.continue": "Continue",
            "pairing.link.refused": "This pairing isn't finished; finish or cancel it first.",
            "pairing.link.expired.title": "QR Code Expired",
            "pairing.link.expired.detail": "Click New QR Code on the Mac.",
            "pairing.link.invalid.title": "Can't Read This QR Code",
            "pairing.link.invalid.detail": "Start pairing again on the Mac.",
            "pairing.approval": "Once confirmed, this iPhone can approve this Mac's agent requests.",
            "pairing.code.instruction %@": "Enter this code on “%@”.",
        ]
        for (key, value) in expected {
            XCTAssertEqual(english[key], value, key)
            XCTAssertNotNil(chinese[key], key)
        }
        for retired in ["pairing.link.source", "pairing.link.footnote", "pairing.link.instruction", "pairing.code.onlyHere",
                        "pairing.confirm.footnote", "pairing.approval %@"] {
            XCTAssertNil(english[retired], retired)
        }
        // The scanner and a link show a refused code the same way (#304).
        XCTAssertEqual(PairingProblemMessage.title(.expired), "pairing.link.expired.title")
        XCTAssertEqual(PairingProblemMessage.symbol(.expired), "clock.badge.exclamationmark")
        XCTAssertEqual(PairingProblemMessage.title(.invalid), "pairing.link.invalid.title")
        XCTAssertEqual(PairingProblemMessage.title(.notAPairingCode), "pairing.link.invalid.title")
        XCTAssertEqual(PairingProblemMessage.detail(.notAPairingCode), "scanner.problem.notAPairingCode")
        XCTAssertEqual(PairingProblemMessage.detail(.deviceLimitReached), "scanner.problem.deviceLimitReached")
        XCTAssertNil(english["scanner.problem.expired"])
        XCTAssertNil(english["scanner.problem.invalid"])
    }
}
