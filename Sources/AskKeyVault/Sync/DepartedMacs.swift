import AskKeyDevices
import Foundation

/// The admissions of each Mac in the member list, by its device ID (credential-sync spec → Removal, leaving, erase and
/// reset → Credentials to Change): a Mac that departed may come back with a new one, and depart again.
struct SyncDepartedMacs {
    private let devices: [SyncDigest: DeviceID]
    /// The newest last.
    private let admissions: [DeviceID: [SyncMemberList.Entry]]

    /// `library` is the one this Mac is in, or was in last, and what is known of any other one is older. Positions compare
    /// only within a library. What is only on a branch not followed comes before what is on the path.
    init(_ list: SyncMemberList, library: SyncID?) {
        let newest = Dictionary(list.entries.map { ($0.library, $0.admittedAt) }, uniquingKeysWith: max)
        func order(_ entry: SyncMemberList.Entry) -> (Int, Date, Int, UInt32) {
            (entry.library == library ? 1 : 0, newest[entry.library] ?? .distantPast, entry.isOnPath ? 1 : 0, entry.position)
        }
        devices = Dictionary(list.entries.map { ($0.admission, $0.device) }) { first, _ in first }
        admissions = Dictionary(grouping: list.entries, by: \.device).mapValues { $0.sorted { order($0) < order($1) } }
    }

    /// Whether the Mac of this admission is a member again, by what its chain said last.
    func isBack(_ admission: SyncDigest) -> Bool {
        guard let newest = devices[admission].flatMap({ admissions[$0]?.last }) else { return false }
        return newest.isOnPath && newest.departure == nil
    }

    /// The later admissions of the same Mac, the next one first.
    func after(_ admission: SyncDigest) -> [SyncDigest] {
        guard let all = devices[admission].flatMap({ admissions[$0] }) else { return [] }
        return all.drop { $0.admission != admission }.dropFirst().map(\.admission)
    }

    /// Whether both are the same Mac's. Nil while the list lacks one of them.
    func areOfOneMac(_ one: SyncDigest, _ other: SyncDigest) -> Bool? {
        guard let device = devices[one], let another = devices[other] else { return nil }
        return device == another
    }
}
