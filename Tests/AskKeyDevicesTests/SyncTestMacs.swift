@testable import AskKeyDevices
import AskKeyDevicesTestSupport
import XCTest

/// Software Macs that sign a library's statements, versions and heads for the chain and
/// eligibility tests. Nothing here asks the chain under test what to write: each test names the
/// envelopes it means, and a recovery envelope is issued only where the body sets keys unless
/// the test says otherwise.
final class SyncTestMacs: @unchecked Sendable {
    typealias T = SyncTestData

    private var identities = [String: SoftwareDeviceIdentity]()
    private var keys = [SyncRecoveryKey]()
    /// Each Mac's latest admission: the digest of its Found or Add.
    private(set) var admissions = [String: SyncDigest]()
    private(set) var statements = [SyncStatement]()

    var found: SyncStatement { statements[0] }

    func identity(_ name: String) throws -> SoftwareDeviceIdentity {
        if let identity = identities[name] { return identity }
        let (identity, _) = try T.signer()
        identities[name] = identity
        return identity
    }

    func card(_ name: String) throws -> DeviceCard { try XCTUnwrap(identity(name).frozenCard) }
    func admission(_ name: String) throws -> SyncDigest { try XCTUnwrap(admissions[name], name) }

    /// The `index`th recovery key of this library, each from its own secret.
    func recoveryKey(_ index: Int = 0) throws -> SyncRecoveryKey {
        while keys.count <= index {
            let offset = UInt8(16 * keys.count)
            keys.append(try T.recoveryKey(secret: Data((0..<16).map { $0 + offset })))
        }
        return keys[index]
    }

    func member(_ name: String, headID: SyncID? = nil) throws -> SyncStatement.Member {
        .init(card: try card(name), headID: headID ?? T.id("head \(name)"), displayName: name)
    }

    func add(_ name: String, headID: SyncID? = nil) throws -> SyncStatement.Body {
        .add(try member(name, headID: headID), enrollmentTag: T.digest("tag \(name)"), enrollerHeadCounter: 1)
    }

    /// A departed entry naming the version `version`, or a synthetic one of `item`, by `name`.
    func departed(_ name: String, item: String = "item", version: SyncItemVersion? = nil) throws -> SyncStatement.DepartedVersion {
        .init(writerAdmission: try admission(name), itemID: version?.itemID ?? T.id(item),
              versionDigest: version?.digest ?? T.digest(item))
    }

    @discardableResult
    func found(_ name: String = "A") async throws -> SyncStatement {
        try await sign(.found(member(name)), as: name, signer: .zero, position: 0, predecessor: .zero, envelopes: [.zero],
                       recoveryEnvelope: nil, library: T.library)
    }

    /// Signs `body` as `signer`'s admission after `predecessor`, the last statement by default.
    /// Member envelopes go to the admissions of `to`, or to zeros for an Add; `envelopes`
    /// replaces them. `identity` signs in place of the signer's own Mac.
    @discardableResult
    func append(_ body: SyncStatement.Body, by signer: String, after predecessor: SyncStatement? = nil, to: [String] = [],
                envelopes: [SyncDigest]? = nil, recoveryEnvelope: Bool? = nil, position: UInt32? = nil,
                identity: String? = nil, library: SyncID = T.library) async throws -> SyncStatement {
        let predecessor = try predecessor ?? XCTUnwrap(statements.last)
        let recipients = try envelopes ?? (body.kind == .add ? [.zero] : to.map { try admission($0) })
        return try await sign(body, as: identity ?? signer, signer: try admission(signer),
                              position: position ?? predecessor.position + 1, predecessor: predecessor.digest,
                              envelopes: recipients, recoveryEnvelope: recoveryEnvelope, library: library)
    }

    private func sign(_ body: SyncStatement.Body, as name: String, signer: SyncDigest, position: UInt32, predecessor: SyncDigest,
                      envelopes: [SyncDigest], recoveryEnvelope: Bool?, library: SyncID) async throws -> SyncStatement {
        let key = try body.recoveryKeysSet.map { set in try XCTUnwrap(keys.first { $0.publicKeys == set }) }
        let issues = recoveryEnvelope ?? (body.recoveryKeysSet != nil)
        let statement = try await SyncStatement.make(
            libraryID: library, position: position, predecessor: predecessor, signer: signer,
            createdAt: UnixTime.date(1_800_000_000 + Int64(position)), body: body,
            envelopes: envelopes.enumerated().map { .init(recipient: $0.element, digest: T.digest("envelope \($0.offset)")) },
            recoveryEnvelope: issues ? T.digest("recovery envelope \(position)") : nil, recoveryKey: key,
            foundDigest: statements.first?.digest ?? .zero, identity: identity(name), approvalReason: "sign")
        statements.append(statement)
        if let admitted = body.admitted, let owner = identities.first(where: { $0.value.frozenCard == admitted.card })?.key {
            admissions[owner] = statement.digest
        }
        return statement
    }

    /// A credential version `name` writes, under its latest admission unless another is named.
    func version(by name: String, item: String = "item", counter: UInt64 = 1, firstEpoch: UInt32 = 1,
                 admission: SyncDigest? = nil, library: SyncID = T.library) throws -> SyncItemVersion {
        let writer = try identity(name)
        return try SyncItemVersion.make(kind: .credential, libraryID: library, itemID: T.id(item), originID: nil,
                                        writerAdmission: admission ?? self.admission(name), firstEpoch: firstEpoch,
                                        writtenAt: UnixTime.date(1_800_000_000),
                                        vector: SyncVersionVector([writer.deviceID: counter]), resolves: [], contentFormat: 1,
                                        content: Data("{}".utf8), identity: writer)
    }

    /// A head `name` writes, listing `versions`.
    func head(by name: String, counter: UInt64 = 5, listing versions: [SyncItemVersion], headID: SyncID? = nil,
              admission: SyncDigest? = nil) throws -> SyncHead {
        try SyncHead.make(libraryID: T.library, headID: headID ?? T.id("head \(name)"),
                          memberAdmission: admission ?? self.admission(name), counter: counter, epoch: 1, chainPosition: 0,
                          chainDigest: found.digest, writtenAt: UnixTime.date(1_800_000_060),
                          versions: versions.map { .init(itemID: $0.itemID, vector: $0.vector, digest: $0.digest) },
                          branches: [], identity: identity(name))
    }

    /// The chain of a Mac that followed Found last, unless the test says otherwise.
    func chain(_ statements: [SyncStatement]? = nil, chosen: Set<SyncDigest> = [],
               following: SyncDigest? = nil) throws -> SyncChain {
        try SyncChain(statements: statements ?? self.statements, found: found.digest, chosen: chosen,
                      following: following ?? found.digest)
    }
}
