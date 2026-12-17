import Foundation
import SwiftUI

/// "Hide account emails", for screen sharing and screenshots (the Windows panel's `hide_emails`).
/// Display only: caches, grouping, history ownership, sync and snapshots keep each original identity,
/// so a masked history still belongs to the account it was read from.
enum AccountPrivacy {
    static let preferenceKey = "hideAccountEmails"

    /// Mirrors the MeterStore setting for AppKit text built outside SwiftUI (the menu bar tooltip).
    /// SwiftUI views read `\.hideAccountEmails` instead so a change redraws them at once.
    static var hidden = false

    /// "e•••@•••.com", as on Windows: the first character and the top-level domain only.
    static func mask(_ email: String) -> String {
        guard let at = email.firstIndex(of: "@") else { return "•••" }
        let first = email[..<at].prefix(1)
        let domain = email[email.index(after: at)...]
        let tld = domain.split(separator: ".", omittingEmptySubsequences: false).last.map(String.init) ?? ""
        return "\(first)•••@•••.\(tld)"
    }

    private static let emailPattern = try! NSRegularExpression(
        pattern: "[A-Z0-9._%+\\-]+@[A-Z0-9\\-]+(?:\\.[A-Z0-9\\-]+)*", options: [.caseInsensitive])

    private static let cursorIDPattern = try! NSRegularExpression(pattern: "Cursor account · [^\\s·]+")

    /// Masks every email address and abbreviated Cursor account ID inside display text, for labels
    /// assembled before the setting is known (account planning, saved quota series).
    static func redact(_ text: String, hide: Bool) -> String {
        guard hide else { return text }
        let text = cursorIDPattern.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: (text as NSString).length),
                                                            withTemplate: "Cursor account")
        guard text.contains("@") else { return text }
        let source = text as NSString
        var result = ""
        var cursor = 0
        for match in emailPattern.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            result += source.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            result += mask(source.substring(with: match.range))
            cursor = match.range.location + match.range.length
        }
        return result + source.substring(from: cursor)
    }

    static func redact(_ text: String?, hide: Bool) -> String? { text.map { redact($0, hide: hide) } }

    /// Workspace and organization names identify an account as well, so they are left out while hidden.
    static func workspace(_ value: String?, hide: Bool) -> String? { hide ? nil : value }

    static func accountHelp(account: String?, identity: ProviderAccountIdentity?, workspace: String? = nil, hide: Bool) -> String {
        if hide { return "Account emails are hidden." }
        let description: String
        if let account {
            description = "Reported account: \(account)"
        } else if let identity {
            description = "Cursor account ID: \(identity.value)"
        } else {
            description = "This provider did not identify the account in this reading."
        }
        guard let workspace, !workspace.isEmpty else { return description }
        return description + "\nWorkspace: \(workspace)"
    }
}

extension ProviderAccountIdentity {
    /// The single-account label; numbered labels need the whole set (`displayLabels(for:hide:)`).
    func label(hide: Bool) -> String { hide ? "Cursor account" : label }

    /// Distinct labels for a set of accounts. Hidden labels are numbered in a stable key order,
    /// so each history keeps its own number while two visible labels could share a suffix.
    static func displayLabels(for identities: [Self], hide: Bool) -> [String: String] {
        guard hide else { return displayLabels(for: identities) }
        let keys = Set(identities.map(\.key)).sorted()
        return Dictionary(uniqueKeysWithValues: keys.enumerated().map { ($0.element, "Cursor account \($0.offset + 1)") })
    }
}

private struct HideAccountEmailsKey: EnvironmentKey { static let defaultValue = false }

extension EnvironmentValues {
    var hideAccountEmails: Bool {
        get { self[HideAccountEmailsKey.self] }
        set { self[HideAccountEmailsKey.self] = newValue }
    }
}
