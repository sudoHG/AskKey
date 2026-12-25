import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices

/// Generated codes go through Vision and the link's parser (#512).
final class QRScanParsingTests: AskKeyAppTestCase {
    func testASyncLinkIsReadLetterForLetter() throws {
        for link in [QRScanFrames.link, QRScanFrames.expiredLink] {
            XCTAssertEqual(QRScanReader.read(try QRScanFrames.frame(link)), .link(link))
        }
        XCTAssertLessThan(try SyncEnrollmentLink(text: QRScanFrames.expiredLink).qrExpiry, Date(), "it has expired")
    }

    func testASyncLinkIsFoundBesideAnotherCode() throws {
        // Vision reports this one before the link, and the link first in the other frames.
        let longAddress = QRScanFrames.webAddress + "?" + String(repeating: "q7", count: 250)
        for codes in [[QRScanFrames.link, QRScanFrames.webAddress], [QRScanFrames.webAddress, QRScanFrames.link],
                      [try QRScanFrames.phoneLink, QRScanFrames.link], [QRScanFrames.link, longAddress]] {
            XCTAssertEqual(QRScanReader.read(try QRScanFrames.frame(codes.map { Data($0.utf8) })), .link(QRScanFrames.link))
        }
    }

    func testAnyOtherCodeGivesNoLink() throws {
        XCTAssertEqual(QRScanReader.read(try QRScanFrames.frame(try QRScanFrames.phoneLink)), .other)
        XCTAssertEqual(QRScanReader.read(try QRScanFrames.frame(QRScanFrames.webAddress)), .other)
        XCTAssertEqual(QRScanReader.read(try QRScanFrames.frame(QRScanFrames.webAddress, try QRScanFrames.phoneLink)), .other)
        let otherPurpose = try QRScanFrames.otherPurposeLink
        XCTAssertEqual(otherPurpose.count, SyncEnrollmentLink.textLength)
        XCTAssertEqual(QRScanReader.read(try QRScanFrames.frame(otherPurpose)), .other)
        XCTAssertEqual(QRScanReader.read(try QRScanFrames.frame(otherPurpose, QRScanFrames.link)), .link(QRScanFrames.link))
        // No text at all.
        XCTAssertEqual(QRScanReader.read(try QRScanFrames.frame([Data([0xFF, 0xFE, 0x00, 0x81, 0x92, 0xC3, 0x28])])), .other)
    }

    func testAFrameWithoutACodeGivesNothing() throws {
        XCTAssertEqual(QRScanReader.read(try QRScanFrames.frame([])), .nothing)
        // Only QR codes count.
        XCTAssertEqual(QRScanReader.read(try QRScanFrames.frame([Data(QRScanFrames.link.utf8)], drawnBy: QRScanFrames.aztecCode)), .nothing)
    }
}
