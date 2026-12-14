import CryptoKit
import Foundation

/// The sync rules for ADR 0015's 3,373-byte signature pair (credential-sync spec → Conventions):
/// a pair covers `label ‖ U`, where `U` is the object's bytes up to the start of its own pair;
/// both halves must verify; sync signers replace a high ECDSA `s` with `n − s` and sync readers
/// refuse `s > n/2`. `HybridSignature` keeps its behavior for ADR 0015's kinds.
enum SyncSignature {
    /// The P-256 group order `n`, big-endian.
    private static let order: [UInt8] = hex("ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551")
    /// `⌊n/2⌋`, the largest `s` a sync reader accepts.
    private static let halfOrder: [UInt8] = hex("7fffffff800000007fffffffffffffffde737d56d38bcf4279dce5617e3192a8")

    /// Signs `label ‖ signedBytes` with the identity's two message keys, with a low `s`.
    static func signWithMessageKey(_ signedBytes: Data, label: Data, identity: any DeviceIdentity) throws -> Data {
        let pair = try identity.signWithMessageKey(label + signedBytes)
        guard pair.count == HybridSignature.byteCount else { throw DeviceIdentityError.unusable }
        return normalized(pair)
    }

    /// Both halves verify over `label ‖ signedBytes` under the card's message keys, and `s` is low.
    static func isValid(_ pair: Data, label: Data, signedBytes: Data, card: DeviceCard) -> Bool {
        hasLowS(pair) && HybridSignature.verify(pair, data: label + signedBytes, curve: card.messagePublicKey,
                                                 lattice: card.latticeKeys?.message)
    }

    static func hasLowS(_ pair: Data) -> Bool {
        // Big-endian numbers of equal length compare as byte strings.
        pair.count == HybridSignature.byteCount && !halfOrder.lexicographicallyPrecedes(pair.dropFirst(32).prefix(32))
    }

    /// The same pair with `s` replaced by `n − s` when `s > n/2`. Both verify under ECDSA.
    static func normalized(_ pair: Data) -> Data {
        guard pair.count == HybridSignature.byteCount, !hasLowS(pair) else { return Data(pair) }
        let s = Array(pair.dropFirst(32).prefix(32))
        var result = [UInt8](repeating: 0, count: 32)
        var borrow = 0
        for index in stride(from: 31, through: 0, by: -1) {
            let difference = Int(order[index]) - Int(s[index]) - borrow
            result[index] = UInt8((difference + 256) % 256)
            borrow = difference < 0 ? 1 : 0
        }
        return Data(pair.prefix(32)) + result + pair.dropFirst(64)
    }

    private static func hex(_ text: String) -> [UInt8] {
        stride(from: 0, to: text.count, by: 2).map {
            let start = text.index(text.startIndex, offsetBy: $0)
            return UInt8(text[start..<text.index(start, offsetBy: 2)], radix: 16)!
        }
    }
}
