import AppKit
import SwiftUI
import AskKeyBroker
import AskKeyVault

enum FrozenFileImportMapping {
    static func component(from file: FileImport.FrozenFile) -> CredentialComponentInput {
        .init(
            name: "FILE",
            value: .file(filename: file.originalFilename, bytes: file.bytes)
        )
    }

    /// `.env` pairs as items delivered by their key name. A key that would
    /// change how a process starts (ADR 0017) is kept in the App instead, so
    /// saving never fails on it after authentication. A replacement still
    /// keeps each existing item's delivery.
    static func components(fromEnv pairs: [(name: String, value: String)]) -> [CredentialComponentInput] {
        pairs.map { pair in
            DeliveryEnvironmentPolicy.denies(pair.name)
                ? .init(name: pair.name, value: .text(pair.value), delivery: .none)
                : .init(name: pair.name, value: .text(pair.value))
        }
    }
}
