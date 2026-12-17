import Foundation

/// Which overview category a project folder belongs to and what kind of work it is. The Activity
/// split groups tokens by these labels instead of raw folder names. A folder no rule matches falls
/// into "Other projects" and "Unsorted" until a rule is added to overrides.json.
struct ProjectTag: Equatable {
    let overview: String
    let workType: String

    static let unmatched = ProjectTag(overview: "Other projects", workType: "Unsorted")
}

/// A folder-name rule. A trailing `*` matches any name that starts with the rest; matching ignores case.
struct ProjectRule: Codable, Equatable {
    let match: String
    let overview: String
    let workType: String

    init(match: String, overview: String, workType: String) {
        self.match = match
        self.overview = overview
        self.workType = workType
    }

    /// Series names the Activity chart uses itself ("Other" folds unranked series, "Unattributed" and
    /// "remainder/…" mark tokens without detail), so a user label must not reuse them.
    static func isReservedLabel(_ label: String) -> Bool {
        let label = label.lowercased()
        return label == "other" || label == "unattributed" || label.hasPrefix("remainder/")
    }

    private enum CodingKeys: String, CodingKey { case match, overview, workType }

    /// Fields are trimmed; a blank field or a reserved label makes the rule invalid, so overrides.json skips and reports it.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func field(_ key: CodingKeys) throws -> String {
            let value = try container.decode(String.self, forKey: key).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else {
                throw DecodingError.dataCorruptedError(forKey: key, in: container, debugDescription: "\(key.stringValue) is empty")
            }
            if key != .match, Self.isReservedLabel(value) {
                throw DecodingError.dataCorruptedError(forKey: key, in: container, debugDescription: "\(value) is reserved")
            }
            return value
        }
        match = try field(.match)
        overview = try field(.overview)
        workType = try field(.workType)
    }
}

/// What the daily Activity bars are split by.
enum ActivitySplit: String, CaseIterable, Identifiable {
    case models, projects, category, workType

    var id: String { rawValue }

    var title: String {
        switch self {
        case .models: return "Models"
        case .projects: return "Projects"
        case .category: return "Category"
        case .workType: return "Work type"
        }
    }

    var caption: String {
        switch self {
        case .models: return "Tokens by model"
        case .projects: return "Tokens by working folder"
        case .category: return "Tokens by overview category"
        case .workType: return "Tokens by type of work"
        }
    }

    /// The split used to be a Models/Projects switch saved as `spreadShowsProjects`; a saved Projects choice carries over.
    static func migrate(_ preferences: UserDefaults) {
        guard preferences.object(forKey: "activitySplit") == nil, preferences.bool(forKey: "spreadShowsProjects") else { return }
        preferences.set(ActivitySplit.projects.rawValue, forKey: "activitySplit")
    }
}

enum ProjectCategories {
    /// Built-in rules for the labels `projectName(cwd:)` itself produces; everything else is the user's
    /// to name in overrides.json. Rules are checked in order, so the more specific ones come first.
    static let defaults: [ProjectRule] = [
        ProjectRule(match: "scratch*", overview: "Scratch", workType: "Unsorted"),
        ProjectRule(match: "home folder", overview: "Home", workType: "Unsorted"),
    ]

    /// The user's rules from overrides.json first, so they win over the defaults.
    static let active: [ProjectRule] = (UserOverrides.shared.projectRules ?? []) + defaults

    /// The first matching rule decides the tag; a name no rule matches is unmatched.
    static func tag(for project: String, rules: [ProjectRule] = active) -> ProjectTag {
        guard let rule = rules.first(where: { matches($0.match, project) }) else { return .unmatched }
        return ProjectTag(overview: canonicalLabel(rule.overview, in: rules.map(\.overview)),
                          workType: canonicalLabel(rule.workType, in: rules.map(\.workType)))
    }

    private static func canonicalLabel(_ label: String, in labels: [String]) -> String {
        let cleaned = label.trimmingCharacters(in: .whitespacesAndNewlines)
        for fallback in [ProjectTag.unmatched.overview, ProjectTag.unmatched.workType] {
            if cleaned.lowercased() == fallback.lowercased() { return fallback }
        }
        return labels.first { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == cleaned.lowercased() }?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? cleaned
    }

    struct SectionRow: Identifiable, Equatable {
        let name: String
        let workType: String
        let tokens: Int64
        var id: String { name }
    }

    struct Section: Identifiable, Equatable {
        let title: String
        let rows: [SectionRow]
        var id: String { title }
        var tokens: Int64 { rows.reduce(0) { $0 + $1.tokens } }
    }

    /// Projects grouped by overview category (or work type): largest first, ties by name so the order is
    /// stable, and the unmatched section last.
    static func sections(_ projects: [(name: String, tokens: Int64)], byWorkType: Bool,
                         rules: [ProjectRule] = active) -> [Section] {
        var groups: [String: [SectionRow]] = [:]
        // Rule matching already ignores case and surrounding spaces. Consolidate those same
        // identities, choosing a stable display name while adding every usage contribution once.
        var consolidated: [String: (name: String, tokens: Int64)] = [:]
        for project in projects {
            let name = project.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = name.lowercased()
            let previous = consolidated[key]
            consolidated[key] = (min(previous?.name ?? name, name), (previous?.tokens ?? 0) + project.tokens)
        }
        for project in consolidated.values {
            let tag = tag(for: project.name, rules: rules)
            groups[byWorkType ? tag.workType : tag.overview, default: []]
                .append(SectionRow(name: project.name, workType: tag.workType, tokens: project.tokens))
        }
        let unmatched = byWorkType ? ProjectTag.unmatched.workType : ProjectTag.unmatched.overview
        return groups.map { title, rows in
            Section(title: title, rows: rows.sorted { $0.tokens != $1.tokens ? $0.tokens > $1.tokens : $0.name < $1.name })
        }.sorted { lhs, rhs in
            let lhsLast = lhs.title == unmatched, rhsLast = rhs.title == unmatched
            if lhsLast != rhsLast { return rhsLast }
            return lhs.tokens != rhs.tokens ? lhs.tokens > rhs.tokens : lhs.title < rhs.title
        }
    }

    static func matches(_ pattern: String, _ name: String) -> Bool {
        let pattern = pattern.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if pattern.hasSuffix("*") { return name.hasPrefix(String(pattern.dropLast())) }
        return name == pattern
    }
}
