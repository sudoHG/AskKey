import AskKeyDevices
import Foundation

/// The account's private database that several `InMemorySyncTransport`s share. A test plays the
/// server, or another writer to the account: it withholds changes from one device, replaces,
/// replays and deletes records, expires change tokens, ignores change tags and deletes a zone.
public final class InMemorySyncServer: @unchecked Sendable {
    private struct Zone {
        /// Change tokens carry it; a token of an earlier generation has expired.
        var generation: Int
        var records: [String: SyncFetchedRecord] = [:]
        /// The sequence of each name's last change, deletions included.
        var changes: [String: Int] = [:]
        /// The device that made each name's last change, if one did.
        var writers: [String: String] = [:]
    }

    private struct View {
        var withholds: (@Sendable (String) -> Bool)?
        /// The withheld changes that this device's reads have passed over.
        var missed: [SyncID: Set<String>] = [:]
        /// When a change this device missed was released to it.
        var released: [SyncID: [String: Int]] = [:]
    }

    private let lock = NSLock()
    private var zones: [SyncID: Zone] = [:]
    private var views: [String: View] = [:]
    private var sequence = 0
    private var overwrites = false

    public init() {}

    /// Saves over any record whatever change tag the save carries, as a hostile server could.
    public var ignoresChangeTags: Bool {
        get { lock.withLock { overwrites } }
        set { lock.withLock { overwrites = newValue } }
    }

    /// Hides every change to a record whose name matches from one device, in every kind of read,
    /// until `release`. The device's fetches still look complete. A refused save still answers with
    /// the record, unless its body is in an asset, which takes a read.
    public func withhold(from device: String, where matches: @escaping @Sendable (String) -> Bool = { _ in true }) {
        lock.withLock { views[device, default: View()].withholds = matches }
    }

    /// Delivers the changes the device missed in its next fetch.
    public func release(to device: String) {
        lock.withLock {
            guard var view = views[device] else { return }
            for (id, names) in view.missed {
                for name in names.sorted() { view.released[id, default: [:]][name] = next() }
            }
            view.withholds = nil
            view.missed = [:]
            views[device] = view
        }
    }

    /// Makes every change token issued so far for this zone expire.
    public func expireChangeTokens(in zone: SyncID) {
        lock.withLock { zones[zone]?.generation = next() }
    }

    /// Every record in the zone, in name order.
    public func records(in zone: SyncID) -> [SyncFetchedRecord] {
        lock.withLock { (zones[zone]?.records ?? [:]).values.sorted { $0.name < $1.name } }
    }

    /// Writes any record, valid or not, over what is there. It gets new system fields.
    public func insert(_ record: SyncFetchedRecord, in zone: SyncID) {
        lock.withLock { _ = store(record, in: &zones[zone, default: Zone(generation: next())]) }
    }

    public func deleteRecord(named name: String, in zone: SyncID) {
        lock.withLock { if zones[zone] != nil { remove(name, from: &zones[zone]!) } }
    }

    public func createZone(_ zone: SyncID) {
        lock.withLock { if zones[zone] == nil { zones[zone] = Zone(generation: next()) } }
    }

    public func deleteZone(_ zone: SyncID) {
        lock.withLock { zones[zone] = nil }
    }

    // MARK: What a transport asks for

    struct Changes {
        let page: SyncInboundPage
        let token: Data
        let moreComing: Bool
    }

    public var libraries: [SyncID] { lock.withLock { zones.keys.sorted() } }

    /// Nil when the token has expired. A read from no token reports no deletion that came before it. With
    /// `leavingOutOwn`, one from a token leaves out what the device saved itself.
    func changes(in id: SyncID, for device: String, since token: Data?, limit: Int?, leavingOutOwn: Bool = false) throws -> Changes? {
        try lock.withLock {
            guard let zone = zones[id] else { throw SyncTransportError.zoneMissing }
            var start = sequence, position = 0
            if let token {
                let parts = String(decoding: token, as: UTF8.self).split(separator: ".").compactMap { Int($0) }
                guard parts.count == 3, parts[0] == zone.generation else { return nil }
                (start, position) = (parts[1], parts[2])
            }
            let view = views[device] ?? View()
            let changed = zone.changes
                .filter { !leavingOutOwn || token == nil || zone.writers[$0.key] != device }
                .map { (name: $0.key, sequence: max($0.value, view.released[id]?[$0.key] ?? 0)) }
                .filter { $0.sequence > position && (zone.records[$0.name] != nil || $0.sequence > start) }
                .sorted { $0.sequence < $1.sequence }
            let visible = changed.filter { view.withholds?($0.name) != true }
            let page = Array(visible.prefix(limit ?? .max))
            let moreComing = page.count < visible.count
            let end = moreComing ? page.last!.sequence : sequence
            let missed = changed.filter { $0.sequence <= end && view.withholds?($0.name) == true }.map(\.name)
            if !missed.isEmpty { views[device]?.missed[id, default: []].formUnion(missed) }
            return Changes(page: SyncInboundPage(records: page.compactMap { zone.records[$0.name] },
                                                 deletions: page.map(\.name).filter { zone.records[$0] == nil }),
                           token: Data("\(zone.generation).\(start).\(end)".utf8), moreComing: moreComing)
        }
    }

    func records(named names: [SyncRecordName], in id: SyncID, for device: String) throws -> [SyncRecordName: SyncFetchedRecord] {
        try lock.withLock {
            guard let zone = zones[id] else { throw SyncTransportError.zoneMissing }
            return Dictionary(uniqueKeysWithValues: Set(names).compactMap { name in
                guard views[device]?.withholds?(name.text) != true, let record = zone.records[name.text] else { return nil }
                return (name, record)
            })
        }
    }

    /// Applies the batch's first `count` records, or all of an atomic one, and says what happened
    /// to each, in the batch's order.
    func apply(_ batch: SyncOutboundBatch, first count: Int, in id: SyncID,
               by device: String) throws -> [(SyncRecordName, SyncSendOutcome)] {
        try lock.withLock {
            let names = batch.saves.map(\.name) + batch.deletions
            precondition(Set(names).count == names.count, "a batch names each record once")
            guard var zone = zones[id] else { throw SyncTransportError.zoneMissing }
            defer { zones[id] = zone }
            let saves = batch.atomic ? batch.saves : Array(batch.saves.prefix(count))
            let refusals = saves.map { refusal(of: $0, in: zone) }
            if batch.atomic, refusals.contains(where: { $0 != nil }) {
                return zip(saves, refusals).map { ($0.name, $1 ?? .failed(.other)) }
            }
            let saved = zip(saves, refusals).map { save, refusal in
                (save.name, refusal ?? .saved(systemFields: store(SyncFetchedRecord(save), in: &zone, by: device)))
            }
            return saved + batch.deletions.prefix(count).map { name in
                remove(name.text, from: &zone, by: device)
                return (name, .deleted)
            }
        }
    }

    // MARK: Under the lock

    private func refusal(of save: SyncOutboundRecord, in zone: Zone) -> SyncSendOutcome? {
        let current = zone.records[save.name.text]
        if overwrites || current?.systemFields == save.systemFields { return nil }
        return current.map(SyncSendOutcome.changedOnServer) ?? .failed(.recordMissing)
    }

    private func store(_ record: SyncFetchedRecord, in zone: inout Zone, by device: String? = nil) -> Data {
        var record = record
        let change = next()
        record.systemFields = Data("change tag \(change)".utf8)
        zone.records[record.name] = record
        zone.changes[record.name] = change
        zone.writers[record.name] = device
        return record.systemFields
    }

    private func remove(_ name: String, from zone: inout Zone, by device: String? = nil) {
        if zone.records.removeValue(forKey: name) != nil { (zone.changes[name], zone.writers[name]) = (next(), device) }
    }

    private func next() -> Int {
        sequence += 1
        return sequence
    }
}

private extension SyncFetchedRecord {
    init(_ save: SyncOutboundRecord) {
        self.init(type: save.name.recordType, name: save.name.text, formatVersion: Int64(SyncLabel.formatVersion),
                  epoch: Int64(save.epoch), body: save.body, envelopes: save.envelopes, enrollmentTag: save.enrollmentTag,
                  systemFields: Data())
    }
}
