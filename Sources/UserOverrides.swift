import Foundation

/// Corrections kept in `~/Library/Application Support/AI Meter/overrides.json`: project folder rules
/// and plan labels for sign-ins whose stored plan tier is out of date. Read once at launch, so
/// restart AI Meter after editing the file.
///
/// Example:
/// {
///   "projectRules": [ { "match": "acme*", "overview": "Acme", "workType": "Coding" } ],
///   "planOverrides": { "someone@example.com": "Max 20x" }
/// }
///
/// `match` is a folder name; a trailing `*` matches any name starting with the rest, and `*` alone matches
/// every folder. A rule missing a field is skipped on its own; the others still apply.
struct UserOverrides: Decodable {
    /// Folder rules that win over the built-in ones.
    var projectRules: [ProjectRule]?
    /// Plan label by sign-in email, used instead of the plan the sign-in reports.
    var planOverrides: [String: String]?
    /// Why some or all of the file was not used, shown beside the project sections; nil when it all applied.
    var problem: String?

    init(projectRules: [ProjectRule]? = nil, planOverrides: [String: String]? = nil) {
        self.projectRules = projectRules
        self.planOverrides = planOverrides
    }

    /// Decodes one rule at a time, so a single malformed rule does not discard the rest of the file.
    private struct LossyRule: Decodable {
        let rule: ProjectRule?
        init(from decoder: Decoder) throws { rule = try? ProjectRule(from: decoder) }
    }

    private enum CodingKeys: String, CodingKey { case projectRules, planOverrides }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        var problems: [String] = []
        if container.contains(.projectRules) {
            if let lossy = try? container.decode([LossyRule].self, forKey: .projectRules) {
                projectRules = lossy.compactMap(\.rule)
                let skipped = lossy.count - (projectRules?.count ?? 0)
                if skipped > 0 {
                    problems.append("\(skipped) project rule\(skipped == 1 ? " was" : "s were") skipped "
                                    + "(each needs a non-empty match, overview and workType; Other and Unattributed are reserved)")
                }
            } else {
                problems.append("projectRules is not a list of rules")
            }
        }
        if container.contains(.planOverrides) {
            if let raw = try? container.decode([String: String].self, forKey: .planOverrides) {
                // A blank plan would replace a real tier with only the marker, so it is skipped and reported.
                planOverrides = raw.compactMapValues {
                    let plan = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                    return plan.isEmpty ? nil : plan
                }
                let blank = raw.count - (planOverrides?.count ?? 0)
                if blank > 0 {
                    problems.append("\(blank) plan correction\(blank == 1 ? " was" : "s were") skipped (the plan is blank)")
                }
            } else {
                problems.append("planOverrides is not a map of email to plan")
            }
        }
        problem = problems.isEmpty ? nil : "overrides.json: " + problems.joined(separator: "; ")
    }

    static let shared = load(from: fileURL)

    static var fileURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AI Meter/overrides.json")
    }

    /// A missing file means no overrides. A file that exists but cannot be opened or parsed applies nothing and
    /// says so in `problem`.
    static func load(from url: URL) -> UserOverrides {
        guard FileManager.default.fileExists(atPath: url.path) else { return UserOverrides() }
        guard let data = try? Data(contentsOf: url) else {
            var overrides = UserOverrides()
            overrides.problem = "overrides.json exists but could not be opened, so none of it applies"
            return overrides
        }
        do {
            return try JSONDecoder().decode(UserOverrides.self, from: data)
        } catch {
            var overrides = UserOverrides()
            overrides.problem = "overrides.json could not be read as JSON, so none of it applies"
            return overrides
        }
    }

    /// The plan to show for a sign-in: the user's correction for that email, marked as set manually, when one
    /// is set; otherwise what the sign-in reports. The correction replaces the reported value rather than
    /// extending it, so a plan another device already corrected is never marked twice. An exact-case key wins
    /// over keys that differ only in case, and among those the first in sorted order wins, so the choice never
    /// depends on dictionary order.
    func plan(reported: String?, email: String?) -> String? {
        guard let email, let planOverrides else { return reported }
        let corrected = planOverrides[email] ?? planOverrides.keys.sorted()
            .first { $0.lowercased() == email.lowercased() }.flatMap { planOverrides[$0] }
        guard let corrected = basePlan(corrected)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !corrected.isEmpty else { return reported }
        return corrected + manualPlanSuffix
    }
}
