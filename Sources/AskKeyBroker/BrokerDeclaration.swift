import Foundation

/// A request's self-declared text: the caller's name and purpose. It is
/// display context only, never an identity or authorization input, and read,
/// write and organize requests check it the same way.
public enum BrokerDeclaration {
    /// Surrounding whitespace and line breaks removed; blank becomes nil.
    public static func sanitized(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Absent text is valid. Present text must fit the field limit, and once
    /// sanitized it must hold no control, format or line-break character
    /// (Unicode Cc, Cf, Zl and Zp), so it can't reorder or push away the
    /// text around it.
    public static func isValid(_ raw: String?) -> Bool {
        guard let raw else { return true }
        guard raw.utf8.count <= BrokerLimits.maximumFieldBytes else { return false }
        return !(sanitized(raw) ?? "").unicodeScalars.contains(where: isRejected)
    }

    private static func isRejected(_ scalar: Unicode.Scalar) -> Bool {
        CharacterSet.controlCharacters.contains(scalar) || CharacterSet.newlines.contains(scalar)
    }
}
