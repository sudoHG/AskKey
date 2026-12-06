import CryptoKit
import Foundation

/// Raw verification and recipient keys in card order.
public struct DeviceLatticeKeys: Hashable, Sendable {
    public let message: Data
    public let recipient: Data
    public let approval: Data
    var all: [Data] { [message, recipient, approval] }

    public init(message: Data, recipient: Data, approval: Data) throws {
        guard #available(macOS 26, iOS 26, *), message.count == 1952, recipient.count == 1184,
              approval.count == 1952, message != approval,
              try MLDSA65.PublicKey(rawRepresentation: message).rawRepresentation == message,
              try MLKEM768.PublicKey(rawRepresentation: recipient).rawRepresentation == recipient,
              try MLDSA65.PublicKey(rawRepresentation: approval).rawRepresentation == approval else {
            throw DeviceCardError.malformed
        }
        self.message = message
        self.recipient = recipient
        self.approval = approval
    }

    init(reading reader: inout ByteReader) throws {
        try self.init(message: reader.readBytes(1952), recipient: reader.readBytes(1184), approval: reader.readBytes(1952))
    }
}

enum HybridSignature {
    static let byteCount = 3373

    static func verify(_ signature: Data, data: Data, curve: P256.Signing.PublicKey, lattice: Data?) -> Bool {
        guard #available(macOS 26, iOS 26, *), signature.count == byteCount, let lattice,
              let dsa = try? MLDSA65.PublicKey(rawRepresentation: lattice),
              let ecdsa = try? P256.Signing.ECDSASignature(rawRepresentation: signature.prefix(64)) else { return false }
        return curve.isValidSignature(ecdsa, for: data) && dsa.isValidSignature(signature.dropFirst(64), for: data)
    }
}
