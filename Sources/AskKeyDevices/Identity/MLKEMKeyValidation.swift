import CryptoKit
import Foundation

/// FIPS 203 §7.2's input check for an ML-KEM-768 encapsulation key that came from outside this
/// device: a peer's card, a recovery key or a recipient to seal to. CryptoKit's
/// `MLKEM768.PublicKey(rawRepresentation:)` checks only the length, so this module parses every
/// such key through `publicKey(_:)`.
enum MLKEMKeyValidation {
    /// `384·k + 32` bytes for k = 3: 768 packed 12-bit coefficients, then the 32-byte seed ρ.
    static let encapsulationKeyByteCount = 1_184
    private static let vectorByteCount = 1_152
    private static let q: UInt16 = 3_329

    /// The type check, that the key is 1,184 bytes, and the modulus check,
    /// `ByteEncode12(ByteDecode12(ek[0..<1152])) == ek[0..<1152]`. ByteDecode12 reduces each
    /// coefficient modulo q = 3,329, so the round trip keeps the bytes exactly when every
    /// coefficient is below q.
    static func isValidEncapsulationKey(_ key: Data) -> Bool {
        guard key.count == encapsulationKeyByteCount else { return false }
        let vector = [UInt8](key.prefix(vectorByteCount))
        // Each 3 bytes hold two coefficients, least significant bits first.
        return stride(from: 0, to: vectorByteCount, by: 3).allSatisfy { (index: Int) -> Bool in
            let byte0 = UInt16(vector[index]), byte1 = UInt16(vector[index + 1]), byte2 = UInt16(vector[index + 2])
            // ByteDecode12, which reduces modulo q.
            let first: UInt16 = (byte0 | (byte1 & 0x0F) << 8) % q
            let second: UInt16 = (byte1 >> 4 | byte2 << 4) % q
            // ByteEncode12 of the two coefficients, compared with the bytes they came from.
            let encoded1: UInt16 = first >> 8 | (second & 0x0F) << 4
            return first & 0xFF == byte0 && encoded1 == byte1 && second >> 4 == byte2
        }
    }

    /// The CryptoKit key, or nil when `key` fails the check above or is not CryptoKit's canonical
    /// encoding.
    @available(macOS 26, iOS 26, *)
    static func publicKey(_ key: Data) -> MLKEM768.PublicKey? {
        guard isValidEncapsulationKey(key), let parsed = try? MLKEM768.PublicKey(rawRepresentation: key),
              parsed.rawRepresentation == key else { return nil }
        return parsed
    }
}
