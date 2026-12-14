import CryptoKit
import Foundation

extension SyncStatement {
    /// The `tip` record: `01 ‖ position[4] ‖ statementDigest[32]`, sealed under the membership
    /// record key with epoch 0 and unsigned. It serializes appends and is only a hint: a tip naming
    /// no known statement is ignored (credential-sync spec → Membership statements → Tip).
    public struct Tip: Hashable, Sendable {
        static let byteCount = 1 + 4 + SyncDigest.byteCount

        public let position: UInt32
        public let statementDigest: SyncDigest

        public init(position: UInt32, statementDigest: SyncDigest) {
            self.position = position
            self.statementDigest = statementDigest
        }

        /// Parses a current-format tip strictly.
        public init(bytes: Data) throws {
            var reader = ByteReader(bytes)
            guard bytes.count == Self.byteCount, (try? reader.readByte()) == SyncLabel.formatVersion,
                  let position = try? reader.readUInt32(), let digest = try? reader.readDigest() else {
                throw SyncRecordError.malformed
            }
            self.init(position: position, statementDigest: digest)
        }

        public var bytes: Data {
            var writer = ByteWriter()
            writer.append(SyncLabel.formatVersion)
            writer.appendUInt32(position)
            writer.append(statementDigest.rawValue)
            return writer.data
        }

        /// Seals the tip under the membership record key, with a fresh nonce.
        public func sealed(membershipRecordKey: SymmetricKey, libraryID: SyncID) throws -> Data {
            try SyncSealing.seal(bytes, key: membershipRecordKey, libraryID: libraryID, name: .tip, epoch: 0)
        }

        /// Opens the `tip` record; a newer format is ignored by the caller.
        public static func open(record sealed: Data, name: SyncRecordName, libraryID: SyncID, formatVersion: Int64,
                                epoch: Int64, membershipRecordKey: SymmetricKey) throws -> SyncOpened<Tip> {
            guard name == .tip else { throw SyncRecordError.wrongBinding }
            guard case .current(let plaintext) = try SyncSealing.open(sealed, key: membershipRecordKey, libraryID: libraryID,
                                                                      name: name, formatVersion: formatVersion, epoch: epoch)
            else { return .newer }
            return try SyncSealing.format(of: plaintext, parse: Self.init(bytes:))
        }
    }
}
