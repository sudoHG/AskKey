import CryptoKit
import Foundation

/// The sync format's domain labels (credential-sync spec → Conventions). `v1(x)` is the spec's
/// `S(x)`: ASCII `AskKey sync `, the text `x`, ASCII ` v1` and one NUL byte, following
/// `DomainLabel.v2`, ADR 0015's `L(x)`. Public because the Vault derives its local table key
/// and row AAD with it.
public enum SyncLabel {
    /// The sync format version: the `v1` in every label, a record's plaintext `formatVersion`
    /// and the first byte of every item, head, statement and tip.
    public static let formatVersion: UInt8 = 1

    public static func v1(_ name: String) -> Data {
        precondition(name.allSatisfy(\.isASCII), "sync labels are ASCII")
        return Data(("AskKey sync " + name + " v1").utf8) + [0]
    }

    /// `H(x)`, SHA-256.
    static func hash(_ parts: Data...) -> SyncDigest {
        var hash = SHA256()
        parts.forEach { hash.update(data: $0) }
        return SyncDigest(rawValue: Data(hash.finalize()))!
    }
}

/// A library, item or head ID: 16 random bytes, never derived from a credential's name or ID.
/// Its text form is 26 characters of lowercase unpadded Base32.
public struct SyncID: Hashable, Sendable, Comparable, CustomStringConvertible {
    public static let byteCount = 16

    public let rawValue: Data

    public init?(rawValue: Data) {
        guard rawValue.count == Self.byteCount else { return nil }
        self.rawValue = Data(rawValue)
    }

    /// Accepts only the canonical text form.
    public init?(text: String) {
        guard let raw = Base32.decode(text, byteCount: Self.byteCount) else { return nil }
        rawValue = raw
    }

    public static func random() -> SyncID { SyncID(rawValue: RandomBytes.make(byteCount))! }

    public var text: String { Base32.encode(rawValue) }
    public var description: String { text }
    var isZero: Bool { rawValue.allSatisfy { $0 == 0 } }

    public static func < (lhs: SyncID, rhs: SyncID) -> Bool { lhs.rawValue.lexicographicallyPrecedes(rhs.rawValue) }

    /// The library's zone, `library_` and the library ID's text: 34 characters.
    public var zoneName: String { "library_" + text }

    /// The library ID a zone name stands for, or nil unless the name is canonical.
    public init?(zoneName: String) {
        guard zoneName.hasPrefix("library_"), let id = SyncID(text: String(zoneName.dropFirst(8))) else { return nil }
        self = id
    }
}

/// A 32-byte SHA-256 digest: an admission (the statement digest of a member's Found or Add), or
/// the digest of an item version, head, statement or recovery envelope.
public struct SyncDigest: Hashable, Sendable, Comparable, CustomStringConvertible {
    public static let byteCount = 32
    public static let zero = SyncDigest(rawValue: Data(count: byteCount))!

    public let rawValue: Data

    public init?(rawValue: Data) {
        guard rawValue.count == Self.byteCount else { return nil }
        self.rawValue = Data(rawValue)
    }

    public var description: String { Base32.encode(rawValue) }

    public static func < (lhs: SyncDigest, rhs: SyncDigest) -> Bool { lhs.rawValue.lexicographicallyPrecedes(rhs.rawValue) }
}

/// The three CloudKit record types, numbered as in the record AAD.
public enum SyncRecordType: UInt8, Sendable {
    case item = 1
    case head = 2
    /// Statements, the tip and recovery envelopes.
    case member = 3
}

/// A sync record's name. The prefixes keep the five kinds apart; a reader sets a record aside
/// unless what it opens matches its name (record binding).
public enum SyncRecordName: Hashable, Sendable, CustomStringConvertible {
    case item(SyncID)
    case head(SyncID)
    case statement(SyncDigest)
    case recoveryEnvelope(SyncDigest)
    case tip

    public var text: String {
        switch self {
        case .item(let id): "i_" + id.text
        case .head(let id): "h_" + id.text
        case .statement(let digest): "s_" + Base32.encode(digest.rawValue)
        case .recoveryEnvelope(let digest): "r_" + Base32.encode(digest.rawValue)
        case .tip: "tip"
        }
    }

    public var description: String { text }

    /// Accepts only canonical names.
    public init?(text: String) {
        if text == "tip" {
            self = .tip
            return
        }
        let body = String(text.dropFirst(2))
        switch text.prefix(2) {
        case "i_": guard let id = SyncID(text: body) else { return nil }; self = .item(id)
        case "h_": guard let id = SyncID(text: body) else { return nil }; self = .head(id)
        case "s_", "r_":
            guard let raw = Base32.decode(body, byteCount: SyncDigest.byteCount) else { return nil }
            let digest = SyncDigest(rawValue: raw)!
            self = text.hasPrefix("s_") ? .statement(digest) : .recoveryEnvelope(digest)
        default: return nil
        }
    }

    public var recordType: SyncRecordType {
        switch self {
        case .item: .item
        case .head: .head
        case .statement, .recoveryEnvelope, .tip: .member
        }
    }
}

extension ByteWriter {
    mutating func appendUInt16(_ value: UInt16) {
        append(Data([UInt8(value >> 8), UInt8(value & 0xFF)]))
    }
}

extension ByteReader {
    mutating func readUInt16() throws -> UInt16 {
        try readBytes(2).reduce(UInt16(0)) { $0 << 8 | UInt16($1) }
    }

    mutating func readSyncID() throws -> SyncID { SyncID(rawValue: try readBytes(SyncID.byteCount))! }
    mutating func readDigest() throws -> SyncDigest { SyncDigest(rawValue: try readBytes(SyncDigest.byteCount))! }
    mutating func readDeviceID() throws -> DeviceID { DeviceID(rawValue: try readBytes(DeviceID.byteCount))! }
}
