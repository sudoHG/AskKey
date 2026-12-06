import AskKeyDevices
import Foundation

/// A list store in memory. Every save and load goes through the list's
/// serialization, as the keychain stores do.
public final class InMemoryPairedDeviceListStore: PairedDeviceListStore, @unchecked Sendable {
    private let lock = NSLock()
    public var owner: DeviceCard?
    private var initial: PairedDeviceList
    private var stored: Data?
    private var failures = 0
    private var loadHook: (@Sendable () throws -> Void)?

    /// Runs at the start of every load; throwing makes the load fail.
    public var beforeLoad: (@Sendable () throws -> Void)? {
        get { lock.withLock { loadHook } }
        set { lock.withLock { loadHook = newValue } }
    }

    public init(_ list: PairedDeviceList = PairedDeviceList()) {
        initial = list
    }

    /// Makes the next `count` saves throw.
    public func failNextSaves(_ count: Int) {
        lock.withLock { failures = count }
    }

    /// The stored serialization; a test may replace it as another build would have written it.
    public var storedBytes: Data? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }

    public func loadPairedDeviceList() throws -> PairedDeviceList {
        try beforeLoad?()
        guard let data = lock.withLock({ stored }) else { return lock.withLock { initial } }
        return try PairedDeviceList(serialized: data, owner: owner)
    }

    public func savePairedDeviceList(_ list: PairedDeviceList) throws {
        let data = try owner.map { try list.serialized(owner: $0) }
        try lock.withLock {
            if failures > 0 {
                failures -= 1
                throw CocoaError(.fileWriteUnknown)
            }
            stored = data
            initial = list
        }
    }
}
