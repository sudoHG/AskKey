@testable import AskKeyDevices
import AskKeyDevicesTestSupport
import CloudKit
import XCTest

/// CloudKit below the sync transport. An engine does what the test scripts, and a plain operation
/// is answered by `onOperation`, through the operation's own blocks.
final class FakeSyncCloudKit: SyncCloudKit, @unchecked Sendable {
    final class Engine: SyncCloudKitEngine, @unchecked Sendable {
        /// As `CKSyncEngine` holds it.
        private(set) weak var delegate: SyncEngineDelegate?
        private let cloudKit: FakeSyncCloudKit

        init(_ delegate: SyncEngineDelegate, _ cloudKit: FakeSyncCloudKit) {
            self.delegate = delegate
            self.cloudKit = cloudKit
        }

        func deliver(_ events: SyncEngineEvent...) { for event in events { delegate?.handle(event) } }
        func fetchChanges(_ options: CKSyncEngine.FetchChangesOptions) async throws {
            cloudKit.fetchOptions = options
            try await cloudKit.onFetch(self)
        }
        func sendChanges(_ options: CKSyncEngine.SendChangesOptions) async throws {
            cloudKit.sendOptions = options
            try await cloudKit.onSend(self)
        }
        func cancelOperations() async { cloudKit.cancelCount += 1 }
        func setHasPendingUntrackedChanges(_ hasChanges: Bool) { cloudKit.hasUntrackedChanges = hasChanges }
    }

    private let lock = NSRecursiveLock()
    private weak var current: Engine?
    private var builtFrom: [Data?] = []
    private var added: [CKDatabaseOperation] = [], answered: [CKDatabaseOperation] = []
    private var answer: @Sendable (CKDatabaseOperation) -> Void = { XCTFail("not expected: \($0)") }

    var onFetch: @Sendable (Engine) async throws -> Void = { $0.deliver(.didFetch) }
    var onSend: @Sendable (Engine) async throws -> Void = { _ in }
    /// A test may set another one while a Mac's lookup of its subscription is still to come.
    var onOperation: @Sendable (CKDatabaseOperation) -> Void {
        get { lock.withLock { answer } }
        set { lock.withLock { answer = newValue } }
    }
    /// Refuses to build an engine from such a state.
    var refusesState: @Sendable (Data?) -> Bool = { _ in false }
    var fetchOptions: CKSyncEngine.FetchChangesOptions?
    var sendOptions: CKSyncEngine.SendChangesOptions?
    var hasUntrackedChanges = false
    var cancelCount = 0

    var engine: Engine? { lock.withLock { current } }
    /// The state that each engine was built from.
    var engineStates: [Data?] { lock.withLock { builtFrom } }
    var operations: [CKDatabaseOperation] { lock.withLock { added } }
    func operations<T>(_ type: T.Type) -> [T] { operations.compactMap { $0 as? T } }
    /// How many of them `onOperation` is done with.
    func answeredCount<T>(_ type: T.Type) -> Int { lock.withLock { answered.count { $0 is T } } }

    func add(_ operation: CKDatabaseOperation) {
        lock.withLock { added.append(operation) }
        onOperation(operation)
        lock.withLock { answered.append(operation) }
    }

    func makeEngine(state: Data?, delegate: SyncEngineDelegate) throws -> any SyncCloudKitEngine {
        try lock.withLock {
            XCTAssertNil(current, "two engines at once")
            if refusesState(state) { throw CocoaError(.coderReadCorrupt) }
            let engine = Engine(delegate, self)
            current = engine
            builtFrom.append(state)
            return engine
        }
    }
}

extension CKError {
    init(_ code: Code, record: CKRecord? = nil, items: [AnyHashable: any Error] = [:]) {
        var info: [String: Any] = [:]
        if let record { info[CKRecordChangedErrorServerRecordKey] = record }
        if !items.isEmpty { info[CKPartialErrorsByItemIDKey] = items }
        self.init(_nsError: NSError(domain: CKErrorDomain, code: code.rawValue, userInfo: info))
    }
}

extension CKServerChangeToken {
    /// One without data. A token has no public initializer.
    static func synthetic() -> CKServerChangeToken {
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        archiver.setClassName("CKServerChangeToken", for: ServerChangeTokenStandIn.self)
        archiver.encode(ServerChangeTokenStandIn(), forKey: NSKeyedArchiveRootObjectKey)
        return try! NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: archiver.encodedData)!
    }
}

/// Archived under the name of the class that it stands in for.
final class ServerChangeTokenStandIn: NSObject, NSSecureCoding {
    static let supportsSecureCoding = true
    override init() {}
    init?(coder: NSCoder) { nil }
    func encode(with coder: NSCoder) {}
}

/// Archived in the place of a record ID's class, and replaced by it when the ID is decoded.
final class RecordIDStandIn: NSObject, NSSecureCoding {
    nonisolated(unsafe) static var onDecode: () -> Void = {}
    static let supportsSecureCoding = true
    override class func classForKeyedUnarchiver() -> AnyClass {
        onDecode()
        return CKRecord.ID.self
    }
    init?(coder: NSCoder) { nil }
    func encode(with coder: NSCoder) {}
}

/// Synthetic records of one library. Nothing opens their bodies.
enum SyncSample {
    static let library = SyncID(rawValue: Data(repeating: 7, count: 16))!
    static let zone = CKRecordZone.ID(library: library)
    static let otherZone = CKRecordZone.ID(zoneName: "inbox_other", ownerName: CKCurrentUserDefaultName)
    static let items = (1...4).map { SyncRecordName.item(SyncID(rawValue: Data(repeating: $0, count: 16))!) }
    static let statement = SyncRecordName.statement(SyncDigest(rawValue: Data(repeating: 8, count: 32))!)
    static let envelope = SyncRecordName.recoveryEnvelope(SyncDigest(rawValue: Data(repeating: 9, count: 32))!)

    static func id(_ name: SyncRecordName) -> CKRecord.ID { CKRecord.ID(recordName: name.text, zoneID: zone) }

    /// As the server returns it.
    static func record(_ name: SyncRecordName, body: Data? = Data("sealed".utf8), asset: URL? = nil) -> CKRecord {
        let record = CKRecord(recordType: name.recordType.cloudKitName, recordID: id(name))
        record["formatVersion"] = Int64(1)
        record["epoch"] = Int64(name.recordType == .member ? 0 : 3)
        record["body"] = body
        record["bodyAsset"] = asset.map(CKAsset.init(fileURL:))
        return record
    }

    /// The system fields of a record with this change tag, which only the server gives out.
    static func systemFields(_ name: SyncRecordName, changeTag: String) -> Data {
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        record(name).encodeSystemFields(with: archiver)
        archiver.encode(changeTag as NSString, forKey: "ETag")
        return archiver.encodedData
    }

    /// System fields that call `RecordIDStandIn.onDecode` when a send prepares the record.
    static func systemFieldsThatCallBack(_ name: SyncRecordName) -> Data {
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        archiver.setClassName(NSStringFromClass(RecordIDStandIn.self), for: CKRecord.ID.self)
        record(name).encodeSystemFields(with: archiver)
        return archiver.encodedData
    }

    static func outbound(_ name: SyncRecordName, count: Int = 8, over systemFields: Data? = nil) -> SyncOutboundRecord {
        SyncOutboundRecord(name: name, epoch: name.recordType == .member ? 0 : 3, body: Data(repeating: 5, count: count),
                           systemFields: systemFields)
    }
}

extension XCTestCase {
    /// A directory that is deleted after the test.
    func syncTestDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("askkey-sync-tests-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
}
