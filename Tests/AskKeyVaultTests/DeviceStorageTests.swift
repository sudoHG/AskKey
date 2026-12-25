@testable import AskKeyDevices
import AskKeyDevicesTestSupport
import CryptoKit
import Foundation
import XCTest
@testable import AskKeyVault

/// The Mac's device identity and paired-device list in the Vault (ADR 0013),
/// on a real temporary library with an in-memory key store.
final class DeviceStorageTests: XCTestCase {
    override func setUpWithError() throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Hybrid device cards require macOS 26") }
    }

    private var libraries: [AgentAccessPolicyLibrary] = []

    override func tearDownWithError() throws {
        for library in libraries { try library.close() }
        libraries = []
    }

    private func makeLibrary() throws -> AgentAccessPolicyLibrary {
        let library = try AgentAccessPolicyLibrary()
        libraries.append(library)
        try library.vault.beginManagementSession(using: .allow)
        return library
    }

    private let owner = SoftwareDeviceIdentity()

    private func syntheticBlobs() throws -> DeviceIdentityKeyBlobs {
        try owner.storedBlobs(platform: .macOS)
    }

    private func syntheticDevice(name: String = "Synthetic Phone") throws -> PairedDevice {
        let card = try DeviceCard.make(identity: SoftwareDeviceIdentity(), platform: .iOS,
                                       createdAt: Date(timeIntervalSince1970: 1_800_000_000))
        let pairingID = try XCTUnwrap(PairingID(rawValue: Data((0..<16).map { _ in UInt8.random(in: .min ... .max) })))
        return PairedDevice(card: card, pairingID: pairingID, displayName: name,
                            pairedAt: Date(timeIntervalSince1970: 1_800_000_100))
    }

    /// Adds a device the way pairing does: the person's authorization, then one list change.
    private func add(_ device: PairedDevice, to library: AgentAccessPolicyLibrary) async throws {
        try library.vault.authorizeDevicePairing(with: device.deviceID, using: .allow)
        try await library.vault.pairedDeviceRegistry().apply(.add(device))
    }

    func testLegacyMigrationRecoversAfterEachMutation() throws {
        enum Interrupt: Error { case powerLoss }
        let blobs = try syntheticBlobs()
        let oldKeys: [(DeviceKeychainAccount, Data)] = [(.messageKey, blobs.message), (.agreementKey, blobs.agreement),
                                                         (.approvalKey, blobs.approval)]
        var boundary = 1
        while true {
            let library = try makeLibrary()
            let key = try library.key
            for (account, data) in oldKeys {
                library.keys.deviceItems[account] = DeviceKeyBlobAuthentication.seal(data, account: account, using: key)
            }
            library.keys.deviceItems[.pairedDevices] = try PairedDeviceListAuthentication.seal(PairedDeviceList(), using: key)
            let cache = Data(#"{"listAccount":"owned","inboxToken":"AQ==","tokenAccount":"owned"}"#.utf8)
            try cache.write(to: library.paths.directory.appendingPathComponent("device-inbox.json"))
            var step = 0
            library.keys.afterDeviceMutation = { _ in
                step += 1
                if step == boundary { throw Interrupt.powerLoss }
            }
            do {
                _ = try library.vault.storedDeviceIdentityKeyBlobs(upgrade: { _ in blobs })
                break
            } catch Interrupt.powerLoss {}
            library.keys.afterDeviceMutation = nil
            try library.reopen()
            let recovered = try library.vault.storedDeviceIdentityKeyBlobs(upgrade: { _ in blobs })
            let inbox = try library.vault.loadDeviceInboxState()
            XCTAssertNil(inbox.listAccount)
            XCTAssertEqual(try library.vault.storedPairedDeviceList().listAccount, "owned")
            XCTAssertNil(inbox.inboxToken)
            XCTAssertEqual(recovered, blobs, "interrupted after mutation \(boundary)")
            XCTAssertEqual(Set(library.keys.deviceItems.keys), [.identityV2, .pairedDevices])
            let authenticated = try XCTUnwrap(library.keys.deviceItems[.pairedDevices])
            XCTAssertTrue(try PairedDeviceListAuthentication.open(authenticated, owner: owner.frozenCard, using: key).devices.isEmpty)
            boundary += 1
        }
        XCTAssertGreaterThan(boundary, 10)
    }

    func testPairingRecoversThePredecessorUntilPublicationAndKeepsThePublishedPinAfterwards() async throws {
        for boundary in 1...4 {
            let library = try makeLibrary()
            try library.vault.saveDeviceIdentityKeyBlobs(syntheticBlobs())
            let old = try syntheticDevice()
            try await add(old, to: library)
            let replacement = PairedDevice(card: old.card, pairingID: try syntheticDevice().pairingID,
                                          displayName: old.displayName, pairedAt: old.pairedAt)
            var step = 0
            if boundary == 4 { library.keys.refusedDeviceDeletion = .writeIntent }
            library.keys.afterDeviceMutation = { _ in
                step += 1
                if step == boundary { throw CancellationError() }
            }
            do { try await add(replacement, to: library); XCTAssertGreaterThanOrEqual(boundary, 3) }
            catch is CancellationError { XCTAssertLessThan(boundary, 3) }
            if boundary == 4 { XCTAssertNotNil(library.keys.deviceItems[.writeIntent]) }
            library.keys.refusedDeviceDeletion = nil
            library.keys.afterDeviceMutation = nil
            try library.reopen()
            XCTAssertEqual(try library.vault.storedPairedDeviceList().devices, [boundary < 3 ? old : replacement])
            XCTAssertNil(library.keys.deviceItems[.writeIntent])
        }
    }

    func testUnreadableLegacyCacheLeavesImportPendingUntilItsAccountCanBeRead() throws {
        let library = try makeLibrary()
        let blobs = try syntheticBlobs()
        let key = try library.key
        for (account, data) in zip(Vault.deviceKeyAccounts, [blobs.message, blobs.agreement, blobs.approval]) {
            library.keys.deviceItems[account] = DeviceKeyBlobAuthentication.seal(data, account: account, using: key)
        }
        let peer = try SoftwareDeviceIdentity().legacyCardBytes(platform: .iOS, at: 1_800_000_000)
        let pair = try XCTUnwrap(PairingID(rawValue: Data(repeating: 7, count: 16)))
        let entry = PairedDevice(card: try DeviceCard(bytes: peer, legacy: true), pairingID: pair,
                                 displayName: "Phone", pairedAt: Date(timeIntervalSince1970: 1_800_000_000))
        let legacy = try PairedDeviceListAuthentication.seal(PairedDeviceList(devices: [entry]), using: key)
        library.keys.deviceItems[.pairedDevices] = legacy
        let cache = library.paths.directory.appendingPathComponent("device-inbox.json")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: false)
        XCTAssertThrowsError(try library.vault.storedDeviceIdentityKeyBlobs(upgrade: { _ in blobs }))
        XCTAssertEqual(library.keys.deviceItems[.pairedDevices], legacy)
        XCTAssertEqual(try library.vault.identityItem(keys: library.keys, key: key)?.installed, false)

        try FileManager.default.removeItem(at: cache)
        try Data(#"{"listAccount":"owned"}"#.utf8).write(to: cache)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: cache.path)
        XCTAssertThrowsError(try library.vault.storedDeviceIdentityKeyBlobs())
        XCTAssertEqual(library.keys.deviceItems[.pairedDevices], legacy)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cache.path)
        try library.reopen()
        XCTAssertEqual(try library.vault.storedDeviceIdentityKeyBlobs(), blobs)
        let list = try library.vault.storedPairedDeviceList()
        XCTAssertEqual(list.listAccount, "owned")
        XCTAssertEqual(list.devices, [entry])
        XCTAssertNil(try library.vault.loadDeviceInboxState().listAccount)
    }

    func testIdentityAndListRoundTripAcrossReopening() async throws {
        let library = try makeLibrary()
        XCTAssertNil(try library.vault.storedDeviceIdentityKeyBlobs(), "a Mac that never paired has no identity")
        XCTAssertTrue(library.keys.deviceItems.isEmpty)
        try library.vault.saveDeviceIdentityKeyBlobs(try syntheticBlobs())
        let device = try syntheticDevice()
        try await add(device, to: library)

        XCTAssertEqual(Set(library.keys.deviceItems.keys),
                       [.identityV2, .pairedDevices])
        library.vault.endManagementSession()
        try library.reopen()
        // Reading needs no management session: messages are verified in the background.
        XCTAssertEqual(try library.vault.storedDeviceIdentityKeyBlobs(), try syntheticBlobs())
        let list = try await library.vault.pairedDeviceRegistry().list()
        XCTAssertEqual(list.devices, [device])
    }

    func testInstalledUnboundListDiscardsTheLegacyAccountCache() async throws {
        let library = try makeLibrary()
        let vault = library.vault
        try vault.saveDeviceIdentityKeyBlobs(try syntheticBlobs())
        let peer = try syntheticDevice()
        try await add(peer, to: library)
        let cache = library.paths.directory.appendingPathComponent("device-inbox.json")
        try Data(#"{"listAccount":"original","inboxToken":"Aw==","tokenAccount":"other"}"#.utf8).write(to: cache)
        _ = try vault.storedDeviceIdentityKeyBlobs()
        XCTAssertEqual(try vault.loadDeviceInboxState(), DeviceInboxState())
        for value in ["", "bad\u{0007}", String(repeating: "x", count: 257), String(repeating: "y", count: 65536)] {
            try JSONEncoder().encode(["listAccount": value, "tokenAccount": "discard"]).write(to: cache)
            _ = try vault.storedDeviceIdentityKeyBlobs()
            XCTAssertEqual(try vault.loadDeviceInboxState(), DeviceInboxState())
        }
        XCTAssertNil(try vault.storedPairedDeviceList().listAccount)
        XCTAssertEqual(try vault.storedPairedDeviceList().devices, [peer])
        XCTAssertFalse(try vault.adoptDeviceListAccount("other"))
    }

    func testListItemIsTheSerializationFollowedByItsTagOverTheExactBytes() async throws {
        let library = try makeLibrary()
        try library.vault.saveDeviceIdentityKeyBlobs(try syntheticBlobs())
        XCTAssertTrue(try library.vault.adoptDeviceListAccount("original"))
        try await add(try syntheticDevice(), to: library)
        let item = try XCTUnwrap(library.keys.deviceItems[.pairedDevices])
        let bytes = item.prefix(item.count - 32)
        // Labels written out byte by byte, independently of the implementation.
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: try library.key, salt: Data(),
                                         info: Data("AskKey paired devices key v1".utf8) + Data([0]),
                                         outputByteCount: 32)
        let expected = HMAC<SHA256>.authenticationCode(
            for: Data("AskKey paired devices v1".utf8) + Data([0]) + bytes, using: key)
        XCTAssertEqual(Data(item.suffix(32)), Data(expected))
        let stored = try await library.vault.pairedDeviceRegistry().list()
        XCTAssertEqual(try PairedDeviceList(serialized: Data(bytes), owner: owner.frozenCard), stored)
        XCTAssertEqual(stored.listAccount, "original")
        var edited = stored
        edited.listAccount = "other"
        XCTAssertThrowsError(try library.vault.savePairedDevices(edited, epoch: library.vault.deviceState.currentEpoch))
        let tampered = try edited.serialized(owner: owner.frozenCard) + item.suffix(32)
        XCTAssertThrowsError(try PairedDeviceListAuthentication.open(tampered, owner: owner.frozenCard, using: library.key))
    }

    func testTamperedOrReencodedListIsRefusedAndNotRepaired() async throws {
        let library = try makeLibrary()
        try library.vault.saveDeviceIdentityKeyBlobs(try syntheticBlobs())
        try await add(try syntheticDevice(), to: library)
        let original = try XCTUnwrap(library.keys.deviceItems[.pairedDevices])

        var flipped = original
        flipped[flipped.startIndex + 10] ^= 0x01
        let bytes = original.prefix(original.count - 32)
        let object = try JSONSerialization.jsonObject(with: bytes)
        // The same list, encoded with other whitespace, keeps the old tag.
        let reencoded = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted]) + original.suffix(32)
        let otherKeyTag = Data(HMAC<SHA256>.authenticationCode(for: bytes, using: SymmetricKey(size: .bits256)))
        for stored in [flipped, reencoded, Data(bytes) + otherKeyTag, Data(original.prefix(31))] {
            let registry = try library.vault.pairedDeviceRegistry()
            library.keys.deviceItems[.pairedDevices] = stored
            do {
                _ = try await registry.list()
                XCTFail("a list that fails authentication is refused")
            } catch {
                XCTAssertEqual(error as? DeviceStorageError, .listRefused)
            }
            do {
                try await registry.apply(.add(try syntheticDevice()))
                XCTFail("a refused list is not overwritten")
            } catch {
                XCTAssertEqual(error as? DeviceStorageError, .servicesStopped)
            }
            XCTAssertEqual(library.keys.deviceItems[.pairedDevices], stored, "nothing repairs the item")
        }
    }

    func testAddingNeedsTheManagementSessionAndThisSessionsAuthorization() async throws {
        let library = try makeLibrary()
        let vault = library.vault
        try vault.saveDeviceIdentityKeyBlobs(try syntheticBlobs())
        let registry = try vault.pairedDeviceRegistry()
        let device = try syntheticDevice()

        await assertRefused(try await registry.apply(.add(device)), .pairingNotAuthorized, "no authorization")
        XCTAssertThrowsError(try vault.authorizeDevicePairing(with: device.deviceID, using: .deny),
                             "a cancelled authentication authorizes nothing")
        await assertRefused(try await registry.apply(.add(device)), .pairingNotAuthorized, "after a cancelled authentication")
        try vault.authorizeDevicePairing(with: try syntheticDevice().deviceID, using: .allow)
        await assertRefused(try await registry.apply(.add(device)), .pairingNotAuthorized, "authorized for another device")
        let remainingPeers = try await library.vault.pairedDeviceRegistry().list().devices
        XCTAssertTrue(remainingPeers.isEmpty)

        try vault.authorizeDevicePairing(with: device.deviceID, using: .allow)
        vault.endManagementSession()
        do {
            try await registry.apply(.add(device))
            XCTFail("an authorization does not outlive the management session")
        } catch VaultError.managementAuthenticationRequired {
        } catch {
            XCTFail("unexpected \(error)")
        }
        XCTAssertThrowsError(try vault.authorizeDevicePairing(with: device.deviceID, using: .allow),
                             "authorizing needs the management session")
        let remainingPeers2 = try await library.vault.pairedDeviceRegistry().list().devices
        XCTAssertTrue(remainingPeers2.isEmpty)
        try vault.beginManagementSession(using: .allow)
        await assertRefused(try await registry.apply(.add(device)), .pairingNotAuthorized,
                            "an authorization from an ended management session is gone")

        try vault.authorizeDevicePairing(with: device.deviceID, using: .allow)
        try await registry.apply(.add(device))
        let second = try syntheticDevice(name: "Synthetic Second Phone")
        await assertRefused(try await registry.apply(.add(second)), .pairingNotAuthorized, "the authorization is used up")
        // Pairing again replaces the entry and its pairing ID; that is an add too.
        let repaired = PairedDevice(card: device.card, pairingID: second.pairingID, displayName: "Synthetic Phone",
                                    pairedAt: device.pairedAt)
        await assertRefused(try await registry.apply(.add(repaired)), .pairingNotAuthorized, "re-pairing")

        // Renaming, delivery records and removal change no trust upward.
        vault.endManagementSession()
        try await registry.apply(.rename(device.deviceID, pairingID: device.pairingID, displayName: "Renamed Phone"))
        try await registry.apply(.recordReached(device.deviceID, pairingID: device.pairingID, at: Date()))
        let renamed = try await registry.list().devices.first?.displayName
        XCTAssertEqual(renamed, "Renamed Phone")
        let removal = try await registry.apply(.remove(device.deviceID, pairingID: device.pairingID))
        XCTAssertEqual(removal, .applied)
        let remaining = try await registry.list().devices
        XCTAssertTrue(remaining.isEmpty)
    }

    func testAnAuthorizationEndsWithItsManagementSessionEvenWithoutACheckInBetween() async throws {
        let library = try makeLibrary()
        let vault = library.vault
        try vault.saveDeviceIdentityKeyBlobs(try syntheticBlobs())
        let registry = try vault.pairedDeviceRegistry()
        let device = try syntheticDevice()
        try vault.authorizeDevicePairing(with: device.deviceID, using: .allow)
        vault.endManagementSession()
        try vault.beginManagementSession(using: .allow)
        await assertRefused(try await registry.apply(.add(device)), .pairingNotAuthorized,
                            "a new management session does not inherit the old authorization")
        let remainingPeers = try await library.vault.pairedDeviceRegistry().list().devices
        XCTAssertTrue(remainingPeers.isEmpty)

        try vault.authorizeDevicePairing(with: device.deviceID, using: .allow)
        vault.lock()
        try library.reopen()
        try vault.beginManagementSession(using: .allow)
        await assertRefused(try await vault.pairedDeviceRegistry().apply(.add(device)), .pairingNotAuthorized,
                            "locking ends the authorization too")
    }

    func testListChangePreparedBeforeARemovalDoesNotRestoreTheDevice() async throws {
        let library = try makeLibrary()
        try library.vault.saveDeviceIdentityKeyBlobs(try syntheticBlobs())
        let device = try syntheticDevice()
        try await add(device, to: library)
        let registry = try library.vault.pairedDeviceRegistry()
        try await registry.apply(.remove(device.deviceID, pairingID: device.pairingID))
        let rename = try await registry.apply(.rename(device.deviceID, pairingID: device.pairingID, displayName: "Late"))
        XCTAssertEqual(rename, .dropped)
        let reached = try await registry.apply(.recordReached(device.deviceID, pairingID: device.pairingID, at: Date()))
        XCTAssertEqual(reached, .dropped)
        let remaining = try await registry.list().devices
        XCTAssertTrue(remaining.isEmpty)
    }

    func testKeyItemsCarryATagOverTheAccountAndBlobAndForeignItemsAreRefused() throws {
        let library = try makeLibrary()
        try library.vault.saveDeviceIdentityKeyBlobs(try syntheticBlobs())
        let stored = library.keys.deviceItems
        let item = try XCTUnwrap(stored[.identityV2])
        let blob = Data(item.dropLast(32))
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: try library.key, salt: Data(),
                                         info: Data("AskKey device key blob key v1\0".utf8), outputByteCount: 32)
        let expected = HMAC<SHA256>.authenticationCode(
            for: Data("AskKey device key blob v1\0device-identity-v2\0".utf8) + blob, using: key)
        XCTAssertEqual(Data(item.suffix(32)), Data(expected))
        for planted in [blob, try XCTUnwrap(stored[.pairedDevices]), blob + Data(repeating: 0, count: 32)] {
            library.keys.deviceItems[.identityV2] = planted
            XCTAssertThrowsError(try library.vault.storedDeviceIdentityKeyBlobs())
        }
        library.keys.deviceItems = stored
        XCTAssertEqual(try library.vault.storedDeviceIdentityKeyBlobs(), try syntheticBlobs())
    }

    func testAnOpenPairingSheetsCheckRenewsTheManagementSession() async throws {
        let clock = DeviceTestClock()
        let library = try AgentAccessPolicyLibrary(now: { clock.now })
        libraries.append(library)
        try library.vault.beginManagementSession(using: .allow)
        for _ in 0..<3 {
            clock.now = clock.now.addingTimeInterval(Vault.managementSessionIdleLimit - 30)
            XCTAssertNoThrow(try library.vault.requireDeviceManagementSession())
        }
        try library.vault.saveDeviceIdentityKeyBlobs(try syntheticBlobs())
        let device = try syntheticDevice()
        try library.vault.authorizeDevicePairing(with: device.deviceID, using: .allow)
        clock.now = clock.now.addingTimeInterval(Vault.managementSessionIdleLimit + 1)
        XCTAssertThrowsError(try library.vault.requireDeviceManagementSession(), "idle expiry still applies without checks")
        try library.vault.beginManagementSession(using: .allow)
        await assertRefused(try await library.vault.pairedDeviceRegistry().apply(.add(device)), .pairingNotAuthorized,
                            "the failed check dropped the authorization")
    }

    func testIdentityIsNeverReplacedAndAPartialIdentityIsUnusable() throws {
        let library = try makeLibrary()
        try library.vault.saveDeviceIdentityKeyBlobs(try syntheticBlobs())
        XCTAssertThrowsError(try library.vault.saveDeviceIdentityKeyBlobs(try syntheticBlobs())) {
            XCTAssertEqual($0 as? DeviceStorageError, .identityExists)
        }
        library.keys.deviceItems[.identityV2] = nil
        library.keys.deviceItems[.agreementKey] = Data([1])
        XCTAssertThrowsError(try library.vault.storedDeviceIdentityKeyBlobs()) {
            XCTAssertEqual($0 as? DeviceStorageError, .incompleteIdentity)
        }
        library.vault.endManagementSession()
        XCTAssertThrowsError(try library.vault.resetDeviceIdentity(), "resetting needs the management session")
    }

    func testCreatingAnIdentityNeedsManagementAndRefusesAListWithoutIdentity() throws {
        let library = try makeLibrary()
        library.keys.deviceItems[.pairedDevices] = Data("synthetic-stale-list".utf8)
        library.vault.endManagementSession()
        XCTAssertThrowsError(try library.vault.saveDeviceIdentityKeyBlobs(try syntheticBlobs()))
        try library.vault.beginManagementSession(using: .allow)
        XCTAssertThrowsError(try library.vault.saveDeviceIdentityKeyBlobs(try syntheticBlobs()))
        XCTAssertEqual(library.keys.deviceItems[.pairedDevices], Data("synthetic-stale-list".utf8))
    }

    func testResetDeletesKeysListAndInboxStateAndClosesTheOldRegistry() async throws {
        let library = try makeLibrary()
        try library.vault.saveDeviceIdentityKeyBlobs(try syntheticBlobs())
        XCTAssertTrue(try library.vault.adoptDeviceListAccount("_synthetic-account"))
        let device = try syntheticDevice()
        try await add(device, to: library)
        try library.vault.saveDeviceInboxState(DeviceInboxState(inboxToken: Data([1]), tokenAccount: "_synthetic-account"))
        let old = try library.vault.pairedDeviceRegistry()

        let oldID = try XCTUnwrap(library.vault.resetDeviceIdentity())
        XCTAssertEqual(Set(library.keys.deviceItems.keys), [.resetIntent])
        try library.vault.finishInboxRemoval(for: oldID)

        XCTAssertTrue(library.keys.deviceItems.isEmpty)
        XCTAssertEqual(try library.vault.loadDeviceInboxState(), DeviceInboxState())
        do {
            _ = try await old.apply(.rename(device.deviceID, pairingID: device.pairingID, displayName: "Late"))
            XCTFail("a registry from before the reset writes nothing")
        } catch {
            XCTAssertEqual(error as? DeviceStorageError, .servicesStopped)
        }
        XCTAssertTrue(library.keys.deviceItems.isEmpty)
        XCTAssertFalse(old === (try library.vault.pairedDeviceRegistry()))
        try library.vault.saveDeviceIdentityKeyBlobs(try SoftwareDeviceIdentity().storedBlobs(platform: .macOS))
        XCTAssertNil(try library.vault.storedPairedDeviceList().listAccount)
    }

    func testResetWithoutRecoverableIDDeletesEveryDeviceAccountAndCanRepeat() throws {
        let library = try makeLibrary()
        for account in DeviceKeychainAccount.allCases { library.keys.deviceItems[account] = Data([0]) }
        XCTAssertNil(try library.vault.resetDeviceIdentity())
        XCTAssertTrue(library.keys.deviceItems.isEmpty)
        XCTAssertNil(try library.vault.resetDeviceIdentity())
        XCTAssertTrue(library.keys.deviceItems.isEmpty)
    }

    func testOnlyAnAuthenticatedResetResumesAndRevokesTheEpoch() async throws {
        let library = try makeLibrary()
        let vault = library.vault
        let blobs = try syntheticBlobs()
        try vault.saveDeviceIdentityKeyBlobs(blobs)
        let old = try vault.pairedDeviceRegistry()
        let saved = library.keys.deviceItems
        let state = DeviceInboxState(inboxToken: Data([3]), tokenAccount: "owned")
        try vault.saveDeviceInboxState(state)
        try Data().write(to: library.paths.directory.appendingPathComponent("device-reset-pending"))
        XCTAssertEqual(try vault.storedDeviceIdentityKeyBlobs(), blobs)
        library.keys.deviceItems[.resetIntent] = DeviceKeyBlobAuthentication.seal(Data([2]), account: .writeIntent,
                                                                                 using: try library.key)
        XCTAssertThrowsError(try vault.storedDeviceIdentityKeyBlobs())
        XCTAssertEqual(library.keys.deviceItems.filter { $0.key != .resetIntent }, saved)
        library.keys.deviceItems[.resetIntent] = nil
        XCTAssertEqual(try vault.loadDeviceInboxState(), state)

        // Stop immediately after the authorized latch reaches storage.
        library.keys.afterDeviceMutation = { if $0 == .resetIntent { throw CancellationError() } }
        XCTAssertThrowsError(try vault.resetDeviceIdentity())
        library.keys.afterDeviceMutation = nil
        XCTAssertNotNil(library.keys.deviceItems[.resetIntent])
        library.keys.deviceItems[.writeIntent] = Data([0])
        let pair = Data(repeating: 8, count: 16)
        let approvals = vault.approvalRequests
        try approvals.addActiveApprovers([pair], revocationCount: approvals.activeApproverRevocationCount())
        vault.endManagementSession()
        let epoch = vault.deviceState.currentEpoch
        XCTAssertThrowsError(try vault.loadPairedDevices(epoch: epoch)) {
            XCTAssertEqual($0 as? DeviceStorageError, .servicesStopped)
        }
        do {
            _ = try await old.list()
            XCTFail("the registry that resumed deletion must be invalid")
        } catch DeviceStorageError.servicesStopped {}
        XCTAssertNil(approvals.activeApproverGeneration(pairingID: pair))
        let oldID = try XCTUnwrap(vault.resumeDeviceReset())
        XCTAssertEqual(oldID, blobs.hybrid?.card.deviceID)
        try vault.finishInboxRemoval(for: oldID)
        XCTAssertTrue(library.keys.deviceItems.isEmpty)
        XCTAssertEqual(try vault.loadDeviceInboxState(), DeviceInboxState())
        XCTAssertFalse(old === (try vault.pairedDeviceRegistry()))
    }

    func testNoDeviceOperationReadsWritesOrDeletesTheVaultKeyItem() async throws {
        let library = try makeLibrary()
        let mutations = library.keys.mutations
        let policyWrites = library.keys.policyWrites
        library.keys.appLoadFailure = SyntheticPolicyFailure()

        try library.vault.saveDeviceIdentityKeyBlobs(try syntheticBlobs())
        _ = try library.vault.storedDeviceIdentityKeyBlobs()
        let device = try syntheticDevice()
        try await add(device, to: library)
        let registry = try library.vault.pairedDeviceRegistry()
        _ = try await registry.list()
        try await registry.apply(.remove(device.deviceID, pairingID: device.pairingID))
        try library.vault.saveDeviceInboxState(DeviceInboxState(tokenAccount: "_synthetic-account"))
        _ = try library.vault.loadDeviceInboxState()
        try library.vault.resetDeviceIdentity()

        XCTAssertEqual(library.keys.mutations, mutations, "the vault-key items were not written or deleted")
        XCTAssertEqual(library.keys.policyWrites, policyWrites)
        XCTAssertNotNil(library.keys.appKey)
    }

    func testLocalEraseStopsDeviceServicesFirstThenRemovesAllFourItems() async throws {
        let library = try makeLibrary()
        try library.vault.saveDeviceIdentityKeyBlobs(try syntheticBlobs())
        XCTAssertTrue(try library.vault.adoptDeviceListAccount("_synthetic-account"))
        let device = try syntheticDevice()
        try await add(device, to: library)
        try library.vault.saveDeviceInboxState(DeviceInboxState(tokenAccount: "_synthetic-account"))
        let registry = try library.vault.pairedDeviceRegistry()
        let keys = library.keys
        let itemsWhenStopped = LockedCount()
        library.vault.setDeviceServicesStopHandler {
            itemsWhenStopped.set(keys.deviceItems.count)
        }

        try await library.vault.eraseLocalLibrary(confirmation: LocalVaultEraseLanguage.english.confirmationText,
                                            language: .english, using: .allow)

        XCTAssertEqual(itemsWhenStopped.value, 2, "the services stop before anything is deleted")
        XCTAssertTrue(library.keys.deviceItems.isEmpty, "the keys and the list are gone")
        XCTAssertFalse(FileManager.default.fileExists(atPath: library.paths.directory.path))
        do {
            try await registry.apply(.rename(device.deviceID, pairingID: device.pairingID, displayName: "Late"))
            XCTFail("a list change that started before the erase writes nothing afterwards")
        } catch {}
        XCTAssertTrue(library.keys.deviceItems.isEmpty)
    }

    func testAnInterruptedEraseKeepsDeviceStorageClosedUntilItFinishes() async throws {
        let library = try makeLibrary()
        try library.vault.saveDeviceIdentityKeyBlobs(try syntheticBlobs())
        let journal = FileLocalVaultEraseJournalStore(url: library.vault.localEraseJournalURL)
        try journal.save(LocalVaultEraseJournalRecord(unauthenticated: .operationsQuiesced))
        XCTAssertThrowsError(try library.vault.storedDeviceIdentityKeyBlobs()) {
            XCTAssertEqual($0 as? DeviceStorageError, .eraseInProgress)
        }
        XCTAssertThrowsError(try library.vault.pairedDeviceRegistry())
        try journal.clear()
        XCTAssertEqual(try library.vault.storedDeviceIdentityKeyBlobs(), try syntheticBlobs())
    }

    func testBackupExportContainsNoDeviceItem() async throws {
        let library = try makeLibrary()
        try SyntheticBackupLibrary.populate(library.vault)
        try library.vault.saveDeviceIdentityKeyBlobs(try syntheticBlobs())
        XCTAssertTrue(try library.vault.adoptDeviceListAccount("_synthetic-account-name"))
        let device = try syntheticDevice(name: "Synthetic Backup Phone")
        try await add(device, to: library)
        try library.vault.saveDeviceInboxState(DeviceInboxState(tokenAccount: "_synthetic-account-name"))

        let export = try library.vault.exportBackup(using: .allow)
        let document = try BackupFileForge.document(of: export)
        XCTAssertEqual(Set(document.keys), ["createdAt", "appVersion", "groups", "credentials"])
        let plaintext = String(decoding: try JSONSerialization.data(withJSONObject: document), as: UTF8.self)
        for marker in ["Synthetic Backup Phone", "synthetic-message-blob", "_synthetic-account-name",
                       device.card.bytes.base64EncodedString(), device.pairingID.rawValue.base64EncodedString()] {
            XCTAssertFalse(plaintext.contains(marker), "the backup carries no device data: \(marker)")
        }
    }

    func testDeviceItemConflictsNameTheirItemAndTheManualRecovery() {
        XCTAssertEqual(Set(DeviceKeychainAccount.allCases.map(\.rawValue)),
                       ["device-message-key", "device-agreement-key", "device-approval-key", "paired-devices",
                        "device-identity-v2", "device-state-write-v2", "device-reset-v2", "sync-writer-mark",
                        "sync-allow-remote"])
        for account in DeviceKeychainAccount.allCases {
            let message = account.itemKind.conflictMessage
            XCTAssertEqual(AppKeyStoreError.conflictingItem(account.itemKind).errorDescription, message)
            for fragment in [account.rawValue, "login.keychain-db", "Keychain Access", "Do not remove vault-key items"] {
                XCTAssertTrue(message.contains(fragment), "\(account): \(fragment)")
            }
        }
    }

    private func assertRefused(_ expression: @autoclosure () async throws -> PairedDeviceChangeOutcome,
                               _ expected: DeviceStorageError, _ message: String,
                               file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await expression()
            XCTFail("expected \(expected): \(message)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? DeviceStorageError, expected, message, file: file, line: line)
        }
    }
}

private final class DeviceTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_800_000_000)
    var now: Date {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }
}

private final class LockedCount: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Int?
    var value: Int? { lock.withLock { stored } }
    func set(_ value: Int) { lock.withLock { stored = value } }
}
