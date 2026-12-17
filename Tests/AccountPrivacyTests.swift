import Foundation

/// Hide account emails, matching the Windows panel's masking: e•••@•••.tld for emails, no workspace
/// names, and numbered Cursor labels that stay distinct and stable. Synthetic identities only.
@main enum AccountPrivacyTests {
    static var checks = 0
    static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        precondition(condition(), message)
        checks += 1
    }

    static func main() {
        check(AccountPrivacy.mask("user@example.com") == "u•••@•••.com", "mask keeps the first character and TLD")
        check(AccountPrivacy.mask("a@host") == "a•••@•••.host", "a domain without dots keeps its whole name as on Windows")
        check(AccountPrivacy.mask("no-at-sign") == "•••", "a non-email is fully masked")

        let text = "Codex user@example.com · 40% left; also Second.Person+tag@work.example.co.uk"
        let redacted = AccountPrivacy.redact(text, hide: true)
        check(redacted == "Codex u•••@•••.com · 40% left; also S•••@•••.uk", "every email in text is masked: \(redacted)")
        check(AccountPrivacy.redact(text, hide: false) == text, "nothing changes while visible")
        check(AccountPrivacy.redact("Plan Pro · Week", hide: true) == "Plan Pro · Week", "text without identities is unchanged")
        check(AccountPrivacy.redact("Cursor account · 12345678…abcdefgh · Pro", hide: true) == "Cursor account · Pro",
              "abbreviated Cursor IDs are removed from assembled labels")
        check(AccountPrivacy.redact(nil, hide: true) == nil, "nil stays nil")

        check(AccountPrivacy.workspace("Team Space", hide: true) == nil, "workspace names are hidden")
        check(AccountPrivacy.workspace("Team Space", hide: false) == "Team Space", "workspace names show while visible")

        let ids = ["auth0|subject-b", "auth0|subject-a", "auth0|subject-c", "auth0|subject-a"].compactMap(ProviderAccountIdentity.init(cursorSubject:))
        let hidden = ProviderAccountIdentity.displayLabels(for: ids, hide: true)
        check(hidden.count == 3, "one label per distinct account")
        check(Set(hidden.values) == ["Cursor account 1", "Cursor account 2", "Cursor account 3"], "numbered labels are distinct")
        check(!hidden.values.contains { $0.contains("subject") }, "no subject text while hidden")
        let reordered = ProviderAccountIdentity.displayLabels(for: ids.reversed(), hide: true)
        check(hidden == reordered, "numbers depend on the account, not the input order")
        check(ProviderAccountIdentity.displayLabels(for: ids, hide: false) == ProviderAccountIdentity.displayLabels(for: ids),
              "visible labels are the existing abbreviated labels")
        check(ids[0].label(hide: true) == "Cursor account", "single labels drop the ID")
        check(AccountPrivacy.accountHelp(account: "user@example.com", identity: ids[0], workspace: "Team Space", hide: true)
              == "Account emails are hidden.", "hidden help omits the account, ID and workspace")
        check(AccountPrivacy.accountHelp(account: "user@example.com", identity: ids[0], workspace: "Team Space", hide: false)
              == "Reported account: user@example.com\nWorkspace: Team Space", "reported account takes precedence")
        check(AccountPrivacy.accountHelp(account: nil, identity: ids[0], workspace: "", hide: false)
              == "Cursor account ID: auth0|subject-b", "fall back to the Cursor ID and omit empty workspaces")
        check(AccountPrivacy.accountHelp(account: nil, identity: nil, hide: false)
              == "This provider did not identify the account in this reading.", "unknown stays explicit")

        print("AccountPrivacyTests passed (\(checks) checks)")
    }
}
