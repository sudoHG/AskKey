import Foundation

/// How two version vectors compare.
public enum SyncVectorOrder: Equatable, Sendable {
    case equal
    /// At least as high everywhere and higher somewhere.
    case dominates
    case dominated
    case concurrent
}

/// What a Mac does with an arriving version, compared with its newest version of the record,
/// sent or not (credential-sync spec → Items → Versions).
public enum SyncArrival: Equatable, Sendable {
    case apply
    case ignore
    case conflict
}

/// A version's vector: for each Mac that wrote the record, its latest counter there. It has 1
/// to 1,024 entries, sorted by device ID and unique, with counters of at least 1. A device
/// without an entry counts as 0.
public struct SyncVersionVector: Hashable, Sendable {
    public static let maximumEntryCount = 1_024
    static let entryByteCount = DeviceID.byteCount + 8

    public struct Entry: Hashable, Sendable {
        public let device: DeviceID
        public let counter: UInt64

        public init(device: DeviceID, counter: UInt64) {
            self.device = device
            self.counter = counter
        }
    }

    public let entries: [Entry]

    /// Sorts the counters by device ID. Throws unless there are 1 to 1,024, each at least 1.
    public init(_ counters: [DeviceID: UInt64]) throws {
        try self.init(sorted: counters.map { Entry(device: $0.key, counter: $0.value) }.sorted { $0.device < $1.device })
    }

    private init(sorted entries: [Entry]) throws {
        guard (1...Self.maximumEntryCount).contains(entries.count), entries.allSatisfy({ $0.counter >= 1 }),
              zip(entries, entries.dropFirst()).allSatisfy({ $0.device < $1.device }) else { throw SyncRecordError.malformed }
        self.entries = entries
    }

    public func counter(for device: DeviceID) -> UInt64 {
        entries.first { $0.device == device }?.counter ?? 0
    }

    public func compare(_ other: SyncVersionVector) -> SyncVectorOrder {
        // Both lists are sorted, and an entry missing on one side counts as 0 there.
        var (index, otherIndex, higher, lower) = (0, 0, false, false)
        while index < entries.count || otherIndex < other.entries.count {
            let mine = index < entries.count ? entries[index] : nil
            let theirs = otherIndex < other.entries.count ? other.entries[otherIndex] : nil
            if let mine, theirs.map({ mine.device < $0.device }) ?? true {
                higher = true
                index += 1
            } else if let theirs, mine.map({ theirs.device < $0.device }) ?? true {
                lower = true
                otherIndex += 1
            } else if let mine, let theirs {
                higher = higher || mine.counter > theirs.counter
                lower = lower || mine.counter < theirs.counter
                index += 1
                otherIndex += 1
            }
        }
        switch (higher, lower) {
        case (false, false): return .equal
        case (true, false): return .dominates
        case (false, true): return .dominated
        case (true, true): return .concurrent
        }
    }

    /// Applied if the arrival dominates; ignored if it is dominated, or equal with the same
    /// digest; a conflict if concurrent, or equal with a different digest.
    public static func arrival(_ vector: SyncVersionVector, digest: SyncDigest, against newest: SyncVersionVector,
                               digest newestDigest: SyncDigest) -> SyncArrival {
        switch vector.compare(newest) {
        case .dominates: .apply
        case .dominated: .ignore
        case .equal: digest == newestDigest ? .ignore : .conflict
        case .concurrent: .conflict
        }
    }

    /// The pointwise maximum. Throws if it would exceed 1,024 entries.
    public func merged(with other: SyncVersionVector) throws -> SyncVersionVector {
        var counters = Dictionary(uniqueKeysWithValues: entries.map { ($0.device, $0.counter) })
        for entry in other.entries { counters[entry.device] = max(counters[entry.device] ?? 0, entry.counter) }
        return try SyncVersionVector(counters)
    }

    /// The same vector with this device's entry set to `counter`.
    public func setting(_ device: DeviceID, to counter: UInt64) throws -> SyncVersionVector {
        var counters = Dictionary(uniqueKeysWithValues: entries.map { ($0.device, $0.counter) })
        counters[device] = counter
        return try SyncVersionVector(counters)
    }

    /// `vectorCount[2] | (deviceID[16] | counter[8]) * vectorCount`.
    func write(to writer: inout ByteWriter) {
        writer.appendUInt16(UInt16(entries.count))
        for entry in entries {
            writer.append(entry.device.rawValue)
            writer.appendUInt64(entry.counter)
        }
    }

    init(reading reader: inout ByteReader) throws {
        let count = Int(try reader.readUInt16())
        guard count >= 1, count <= Self.maximumEntryCount, count * Self.entryByteCount <= reader.remainingCount
        else { throw SyncRecordError.malformed }
        var entries = [Entry]()
        entries.reserveCapacity(count)
        for _ in 0..<count {
            entries.append(Entry(device: try reader.readDeviceID(), counter: try reader.readUInt64()))
        }
        try self.init(sorted: entries)
    }
}
