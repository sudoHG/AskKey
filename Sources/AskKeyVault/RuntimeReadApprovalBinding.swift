import CryptoKit
import Foundation
import AskKeyBroker

/// App-only binding: the helper supplies the run request, never the projection
/// or the resolved executable.
struct RuntimeReadApprovalBinding: Encodable {
    let domain = "AskKey read approval v3"
    let request: BrokerTextRunRequest
    /// The absolute path and file identity the App resolved `command[0]` to.
    let executable: BrokerRunExecutable
    let credentialID: String
    let metadataDigest: String

    init(request: BrokerTextRunRequest, executable: BrokerRunExecutable, credentialID: String,
         metadata: CredentialComponentMetadata?) throws {
        self.request = request
        self.executable = executable
        self.credentialID = credentialID
        // Unavailable metadata still permits an approval to be denied, but can
        // never pass the post-approval projection check.
        metadataDigest = try metadata.map(Self.metadataDigest)
            ?? Self.digest(Data("AskKey unavailable component metadata v1".utf8))
    }

    static func metadataDigest(_ metadata: CredentialComponentMetadata) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return digest(try encoder.encode(metadata))
    }

    func payloadDigest() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return Self.digest(try encoder.encode(self))
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
