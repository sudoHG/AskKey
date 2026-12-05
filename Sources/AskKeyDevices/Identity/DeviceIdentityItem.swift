import CryptoKit
import Foundation

/// The lattice handles and the signed card persisted alongside the original curve handles.
public struct HybridDeviceKeyBlobs: Hashable, Sendable {
    public let message: Data
    public let recipient: Data
    public let approval: Data
    public let card: DeviceCard

    public init(message: Data, recipient: Data, approval: Data, card: DeviceCard) {
        self.message = message
        self.recipient = recipient
        self.approval = approval
        self.card = card
    }
}

public struct DeviceIdentityItem: Sendable {
    public let installed: Bool
    public let importSource: Data
    public let blobs: DeviceIdentityKeyBlobs
    public let bytes: Data

    public init(blobs: DeviceIdentityKeyBlobs, installed: Bool, importSource: Data) throws {
        guard let hybrid = blobs.hybrid, importSource.count == 32,
              !installed || importSource == Data(count: 32) else { throw DeviceIdentityError.unusable }
        var writer = ByteWriter()
        writer.append(2)
        writer.append(installed ? 1 : 0)
        writer.append(importSource)
        for blob in [blobs.message, blobs.agreement, blobs.approval, hybrid.message, hybrid.recipient, hybrid.approval] {
            guard !blob.isEmpty, blob.count <= 32768 else { throw DeviceIdentityError.unusable }
            writer.appendLengthPrefixed(blob)
        }
        writer.append(hybrid.card.bytes)
        self.bytes = writer.data
        self.installed = installed
        self.importSource = importSource
        self.blobs = blobs
    }

    public init(bytes: Data) throws {
        guard bytes.count <= 262144 else { throw DeviceIdentityError.unusable }
        var reader = ByteReader(bytes)
        guard try reader.readByte() == 2 else { throw DeviceIdentityError.unusable }
        let phase = try reader.readByte()
        guard phase <= 1 else { throw DeviceIdentityError.unusable }
        let source = try reader.readBytes(32)
        let handles = try (0..<6).map { _ in try reader.readLengthPrefixed(maximumCount: 32768) }
        let card = try DeviceCard(bytes: reader.readBytes(DeviceCard.byteCount))
        try reader.finish()
        let hybrid = HybridDeviceKeyBlobs(message: handles[3], recipient: handles[4], approval: handles[5], card: card)
        try self.init(blobs: DeviceIdentityKeyBlobs(message: handles[0], agreement: handles[1], approval: handles[2],
                                                    hybrid: hybrid), installed: phase == 1, importSource: source)
    }
}
