import Foundation

/// Environment names a delivery mapping may not target, because they change
/// how the target process loads code or starts (ADR 0017).
///
/// Writes that set a mapping refuse these names. A credential that already
/// has one keeps it, and delivery refuses it before any approval and again at
/// spawn. Stored-metadata validation does not apply this list, so an existing
/// mapping never reads as tampering.
public enum DeliveryEnvironmentPolicy {
    /// A write set a delivery mapping to a denied name. The text is the
    /// library notice; it names the mapping, never a value.
    public struct DeniedMapping: Error, Equatable, LocalizedError {
        public let name: String

        public init(name: String) { self.name = name }

        public var errorDescription: String? { "Change the mapping \(name) to use this credential." }
    }

    private static let prefixes = ["DYLD_", "LD_", "GIT_CONFIG", "LUA_INIT"]

    private static let names: Set<String> = [
        // Shells
        "PATH", "BASH_ENV", "ENV", "ZDOTDIR", "PROMPT_COMMAND", "PS4", "SHELLOPTS", "BASHOPTS",
        // Runtimes
        "NODE_OPTIONS", "NODE_PATH", "PYTHONSTARTUP", "PYTHONPATH", "PYTHONHOME", "PYTHONBREAKPOINT",
        "PERL5OPT", "PERL5LIB", "PERLLIB", "PERL5DB", "RUBYOPT", "RUBYLIB",
        "JAVA_TOOL_OPTIONS", "_JAVA_OPTIONS", "JDK_JAVA_OPTIONS", "CLASSPATH", "OPENSSL_CONF",
        // Git and SSH
        "GIT_SSH", "GIT_SSH_COMMAND", "GIT_EXEC_PATH", "GIT_ASKPASS", "GIT_EDITOR", "GIT_PAGER",
        "GIT_EXTERNAL_DIFF", "GIT_PROXY_COMMAND", "GIT_TEMPLATE_DIR", "SSH_ASKPASS",
        // Command hooks
        "EDITOR", "VISUAL", "PAGER", "MANPAGER", "LESSOPEN", "LESSCLOSE",
    ]

    /// Whether `name`, upper-cased in ASCII only, is a denied name or starts
    /// with a denied prefix.
    public static func denies(_ name: String) -> Bool {
        let upper = String(decoding: name.utf8.map { (0x61...0x7a).contains($0) ? $0 - 0x20 : $0 }, as: UTF8.self)
        return names.contains(upper) || prefixes.contains { upper.hasPrefix($0) }
    }

    /// The first mapping in `deliveries` to a denied name that `stored`, the
    /// credential's current deliveries, does not already have. A mapping the
    /// credential already has is carried unchanged.
    public static func firstDenied(
        _ deliveries: [BrokerComponentDelivery],
        keeping stored: [BrokerComponentDelivery] = []
    ) -> String? {
        deliveries.first { delivery in
            guard let name = delivery.environmentVariable, denies(name) else { return false }
            return !stored.contains(delivery)
        }?.environmentVariable
    }

    /// Refuses a write that sets a denied mapping (`DeniedMapping`).
    public static func checkWrite(
        _ deliveries: [BrokerComponentDelivery],
        keeping stored: [BrokerComponentDelivery] = []
    ) throws {
        if let name = firstDenied(deliveries, keeping: stored) { throw DeniedMapping(name: name) }
    }

    /// Refuses delivering anything when one environment name is denied, for
    /// text values and temporary-file paths alike: `invalidCredentialMapping`,
    /// which the Broker answers as `invalid_request`.
    public static func checkDelivery(_ environmentNames: [String]) throws {
        if environmentNames.contains(where: denies) { throw BrokerTextRuntimeError.invalidCredentialMapping }
    }
}
