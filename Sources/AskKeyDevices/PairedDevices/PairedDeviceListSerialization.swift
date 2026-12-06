import CryptoKit
import Foundation

/// A versioned serialization of the list for the stores in #287 and #289.
/// Decoding re-verifies every card and refuses anything that is not a valid
/// list; it never repairs one. Version 2 (ADR 0014 → Approvers) adds the
/// approval flag to every entry. Version 3 also binds the owner and upgrade state.
extension PairedDeviceList {
    public static let serializationVersion = 3
    static let firstSerializationVersion = 1

    public static func validAccount(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 256 && name.rangeOfCharacter(from: .controlCharacters) == nil
    }

    private struct Document: Codable {
        let version: Int
        var owner: Data?
        var listAccount: String?
        let devices: [Entry]
        /// Absent when no unpair notice is owed, so earlier lists keep their exact bytes.
        var unpairNotices: [StoredNotice]?
    }

    private struct StoredNotice: Codable {
        let card: Data
        let pairingID: Data
        let expiresAt: Int64
    }

    private struct Entry: Codable {
        let card: Data
        let pairingID: Data
        let displayName: String
        let pairedAt: Int64
        let lastReachedAt: Int64?
        let lastDeliveryCheck: Check?
        /// Required from version 2 on; a version 1 entry has none.
        let approver: Bool?
        var phase: StoredPhase?
        var transaction: UpgradeTransaction?
        var receipt: Data?
        var acknowledgement: DeviceEnvelope?
        var acknowledgementPending: Bool?
        var legacyPublication: DeviceEnvelope?
    }

    private struct Check: Codable {
        let state: String
        let time: Int64
        var messageID: Data?
    }

    /// The stored phase. A build before the automatic upgrade also stored `answering` on the iPhone and
    /// `authorizing` on the Mac while waiting for consent; reading finishes those steps.
    private enum StoredPhase: String, Codable {
        case legacy, offered, answering, ready, authorizing, committing, active

        init(_ phase: UpgradePhase) { self = StoredPhase(rawValue: phase.rawValue)! }

        var phase: UpgradePhase {
            switch self {
            case .answering: .ready
            case .authorizing: .committing
            default: UpgradePhase(rawValue: rawValue)!
            }
        }

        var waitedForConsent: Bool { self == .answering || self == .authorizing }
    }

    private static func encode(_ document: Document) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(document)
    }

    public func serialized(owner: DeviceCard? = nil) throws -> Data {
        guard owner != nil || (listAccount == nil && unpairNotices.isEmpty && devices.allSatisfy({
            $0.phase == .legacy && !$0.card.isHybrid && $0.legacyPublication == nil
        })) else {
            throw PairedDeviceListError.malformed
        }
        guard listAccount.map(Self.validAccount) != false else { throw PairedDeviceListError.malformed }
        let entries = devices.map { device in
            Entry(card: device.card.bytes, pairingID: device.pairingID.rawValue, displayName: device.displayName,
                  pairedAt: UnixTime.seconds(device.pairedAt), lastReachedAt: device.lastReachedAt.map(UnixTime.seconds),
                  lastDeliveryCheck: device.lastDeliveryCheck.map { Self.encode($0, messageID: device.pendingCheckID) }, approver: device.isApprover,
                  phase: owner == nil ? nil : StoredPhase(device.phase), transaction: device.transaction, receipt: device.receipt,
                  acknowledgement: device.acknowledgement, acknowledgementPending: device.acknowledgement.map { _ in device.acknowledgementPending },
                  legacyPublication: device.legacyPublication)
        }
        let notices = unpairNotices.map {
            StoredNotice(card: $0.card.bytes, pairingID: $0.pairingID.rawValue, expiresAt: UnixTime.seconds($0.expiresAt))
        }
        return try Self.encode(Document(version: owner == nil ? 2 : 3, owner: owner.map { UpgradeProof.hash($0.bytes) },
                                        listAccount: listAccount, devices: entries, unpairNotices: notices.isEmpty ? nil : notices))
    }

    public init(serialized data: Data, owner: DeviceCard? = nil) throws {
        guard data.count <= 1_048_576, let document = try? JSONDecoder().decode(Document.self, from: data),
              owner == nil ? [1, 2].contains(document.version) : document.version == 3,
              document.owner == owner.map({ UpgradeProof.hash($0.bytes) }),
              (owner != nil || document.listAccount == nil), document.listAccount.map(Self.validAccount) != false,
              document.devices.count <= Self.maximumCount else {
            throw PairedDeviceListError.malformed
        }
        let hasFlags = document.version >= 2
        var seenKeys = Set<Data>()
        var devices: [PairedDevice] = []
        var finishedConsent = false
        for entry in document.devices {
            guard let card = try? DeviceCard(bytes: entry.card, legacy: entry.phase != .active),
                  let pairingID = PairingID(rawValue: entry.pairingID),
                  entry.displayName == DeviceDisplayName.clean(entry.displayName),
                  Self.isValidTime(entry.pairedAt), Self.isValidTime(entry.lastReachedAt ?? 0),
                  !hasFlags || entry.approver != nil else {
                throw PairedDeviceListError.malformed
            }
            let check = try entry.lastDeliveryCheck.map(Self.decode)
            var device = PairedDevice(card: card, pairingID: pairingID, displayName: entry.displayName,
                                      pairedAt: UnixTime.date(entry.pairedAt),
                                      lastReachedAt: entry.lastReachedAt.map(UnixTime.date), lastDeliveryCheck: check)
            if let bytes = entry.lastDeliveryCheck?.messageID {
                guard case .pending = check, let id = MessageID(rawValue: bytes) else { throw PairedDeviceListError.malformed }
                device.pendingCheckID = id
            }
            device.isApprover = hasFlags && entry.approver == true
            if let owner {
                guard let phase = entry.phase else { throw PairedDeviceListError.malformed }
                device.phase = phase.phase
                device.transaction = entry.transaction
                device.receipt = entry.receipt
                guard (entry.acknowledgement != nil) == (entry.acknowledgementPending != nil) else { throw PairedDeviceListError.malformed }
                device.acknowledgement = entry.acknowledgement
                device.acknowledgementPending = entry.acknowledgementPending == true
                device.legacyPublication = entry.legacyPublication
                if try device.finishPreReleaseConsent(owner: owner, waitingForConsent: phase.waitedForConsent) { finishedConsent = true }
                let keys = try device.validate(owner: owner)
                guard seenKeys.isDisjoint(with: keys) else { throw PairedDeviceListError.keyConflict }
                seenKeys.formUnion(keys)
            } else if entry.phase != nil || entry.transaction != nil || entry.receipt != nil || entry.legacyPublication != nil
                        || entry.acknowledgement != nil || entry.acknowledgementPending != nil {
                throw PairedDeviceListError.malformed
            }
            devices.append(device)
        }
        do {
            try self.init(devices: devices)
            listAccount = document.listAccount
            unpairNotices = try Self.decode(document.unpairNotices, owner: owner, devices: devices)
            if let owner {
                // A finished pre-release step re-encodes differently; its stored form must still be canonical.
                guard try (finishedConsent ? Self.encode(document) : serialized(owner: owner)) == data,
                      devices.allSatisfy({ entry in
                          entry.phase == .legacy || devices.filter { $0.pairingID == entry.pairingID }.count == 1
                      }) else { throw PairedDeviceListError.malformed }
            }
        } catch {
            throw PairedDeviceListError.malformed
        }
    }

    /// Each notice names a removed pairing: an upgraded card that is neither this device's nor an entry's
    /// device, a pairing ID no entry holds, and no two notices for one device or pairing.
    private static func decode(_ stored: [StoredNotice]?, owner: DeviceCard?, devices: [PairedDevice]) throws -> [PendingUnpairNotice] {
        guard let stored else { return [] }
        guard let owner, !stored.isEmpty, stored.count <= maximumCount else { throw PairedDeviceListError.malformed }
        var notices: [PendingUnpairNotice] = []
        for item in stored {
            guard let card = try? DeviceCard(bytes: item.card), card.isHybrid, let pairingID = PairingID(rawValue: item.pairingID),
                  isValidTime(item.expiresAt), card.compressedPublicKeys.isDisjoint(with: owner.compressedPublicKeys),
                  !devices.contains(where: { $0.deviceID == card.deviceID || $0.pairingID == pairingID }),
                  !notices.contains(where: { $0.deviceID == card.deviceID || $0.pairingID == pairingID }) else {
                throw PairedDeviceListError.malformed
            }
            notices.append(PendingUnpairNotice(card: card, pairingID: pairingID, expiresAt: UnixTime.date(item.expiresAt)))
        }
        return notices
    }

    private static func isValidTime(_ seconds: Int64) -> Bool {
        (0...UnixTime.maximumSeconds).contains(seconds)
    }

    private static func encode(_ result: DeliveryCheckResult, messageID: MessageID?) -> Check {
        switch result {
        case .pending(let date): return Check(state: "pending", time: UnixTime.seconds(date), messageID: messageID?.rawValue)
        case .replied(let date): return Check(state: "replied", time: UnixTime.seconds(date))
        case .noReply(let date): return Check(state: "noReply", time: UnixTime.seconds(date))
        }
    }

    private static func decode(_ check: Check) throws -> DeliveryCheckResult {
        guard isValidTime(check.time) else { throw PairedDeviceListError.malformed }
        let date = UnixTime.date(check.time)
        switch check.state {
        case "pending": return .pending(sentAt: date)
        case "replied": return .replied(at: date)
        case "noReply": return .noReply(sentAt: date)
        default: throw PairedDeviceListError.malformed
        }
    }
}
