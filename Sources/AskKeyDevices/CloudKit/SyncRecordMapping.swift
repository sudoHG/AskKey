import CloudKit
import Foundation

/// A sync record's CloudKit form (credential-sync spec → Sealed records and CloudKit layout). The
/// field names equal the schema file's.
enum SyncRecordMapping {
    enum Field: String {
        case body, bodyAsset, epoch, formatVersion
        /// `SyncMember` only.
        case enrollmentTag, envelopes
    }

    /// The record to save. `asset` holds the body, if that goes into one. A field the new version
    /// does not have is cleared: CloudKit would keep the old value, and a record with a body and an
    /// asset is refused by every reader.
    static func record(for outbound: SyncOutboundRecord, in zoneID: CKRecordZone.ID, asset: URL?) -> CKRecord {
        let recordID = CKRecord.ID(recordName: outbound.name.text, zoneID: zoneID)
        let type = outbound.name.recordType
        // System fields of another record are not used. The save then creates, and CloudKit refuses
        // that if the record exists.
        let replaced = outbound.systemFields.flatMap(decode).flatMap {
            $0.recordType == type.cloudKitName && $0.recordID.recordName == recordID.recordName
                && $0.recordID.zoneID.zoneName == zoneID.zoneName ? $0 : nil
        }
        let record = replaced ?? CKRecord(recordType: type.cloudKitName, recordID: recordID)
        record[.formatVersion] = Int64(SyncLabel.formatVersion)
        record[.epoch] = Int64(outbound.epoch)
        record[.body] = asset == nil ? outbound.body : nil
        record[.bodyAsset] = asset.map(CKAsset.init(fileURL:))
        if type == .member {
            record[.envelopes] = outbound.envelopes
            record[.enrollmentTag] = outbound.enrollmentTag
        }
        return record
    }

    /// The record as the server's claim, with its asset read. Throws only when CloudKit gave no
    /// readable file for the asset, which says nothing about the record.
    static func fetched(_ record: CKRecord) throws -> SyncFetchedRecord {
        let name = record.recordID.recordName
        let type = SyncRecordType(cloudKitName: record.recordType)
        return SyncFetchedRecord(
            // A type this version does not know has no case. It is passed on as one that its name
            // does not belong to, without its body, so that the reader sets it aside.
            type: type ?? (SyncRecordName(text: name)?.recordType == .item ? .head : .item),
            name: name,
            formatVersion: record[.formatVersion] as? Int64 ?? 0,
            // No epoch is not epoch 0, the right one for a `SyncMember`. Readers refuse -1.
            epoch: record[.epoch] as? Int64 ?? -1,
            body: try type.flatMap { try body(of: record, limit: SyncSealing.maximumSealedCount(for: $0)) },
            envelopes: record[.envelopes] as? Data,
            enrollmentTag: record[.enrollmentTag] as? Data,
            systemFields: systemFields(of: record)
        )
    }

    private static func body(of record: CKRecord, limit: Int) throws -> Data? {
        switch (record[.body], record[.bodyAsset]) {
        case (let body as Data, nil): body
        case (nil, let asset as CKAsset): try contents(of: asset, limit: limit)
        default: nil
        }
    }

    /// Nil when the file is over `limit`, which is checked on the open file before it is read.
    private static func contents(of asset: CKAsset, limit: Int) throws -> Data? {
        guard let url = asset.fileURL else { throw CocoaError(.fileNoSuchFile) }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let count = try file.seekToEnd()
        guard count <= limit else { return nil }
        try file.seek(toOffset: 0)
        let contents = try file.read(upToCount: Int(count)) ?? Data()
        guard contents.count == count else { throw CocoaError(.fileReadCorruptFile) }
        return contents
    }

    /// The record's ID, type and change tag, without its fields.
    static func systemFields(of record: CKRecord) -> Data {
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: archiver)
        return archiver.encodedData
    }

    private static func decode(_ systemFields: Data) -> CKRecord? {
        guard let unarchiver = try? NSKeyedUnarchiver(forReadingFrom: systemFields) else { return nil }
        defer { unarchiver.finishDecoding() }
        return CKRecord(coder: unarchiver)
    }
}

extension SyncRecordType {
    var cloudKitName: CKRecord.RecordType {
        switch self {
        case .item: "SyncItem"
        case .head: "SyncHead"
        case .member: "SyncMember"
        }
    }

    init?(cloudKitName: CKRecord.RecordType) {
        guard let type = [Self.item, .head, .member].first(where: { $0.cloudKitName == cloudKitName }) else { return nil }
        self = type
    }
}

extension CKRecord {
    subscript(_ field: SyncRecordMapping.Field) -> (any CKRecordValueProtocol)? {
        get { self[field.rawValue] }
        set { self[field.rawValue] = newValue }
    }
}
