import Foundation

/// Project categories, work types and manual corrections. All names and emails are synthetic.
@main enum ProjectCategoriesTests {
    static var checks = 0
    static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        precondition(condition(), message)
        checks += 1
    }

    static func main() {
        let defaults = ProjectCategories.defaults
        let unmatched = ProjectTag.unmatched

        // Built-in rules cover only the labels projectName(cwd:) produces itself.
        check(ProjectCategories.tag(for: "Scratch sessions", rules: defaults)
              == ProjectTag(overview: "Scratch", workType: "Unsorted"), "scratch sessions have no work type")
        check(ProjectCategories.tag(for: "Home folder", rules: defaults)
              == ProjectTag(overview: "Home", workType: "Unsorted"), "home folder")
        check(ProjectCategories.tag(for: "acme-api", rules: defaults) == unmatched,
              "a folder the user has not named falls into Other projects and Unsorted")
        check(ProjectCategories.tag(for: "", rules: defaults) == unmatched, "an empty name matches no rule")

        // User rules: exact and prefix matching, case-insensitive, first match wins.
        let acme = ProjectTag(overview: "Acme", workType: "Coding")
        let rules = [
            ProjectRule(match: "acme-docs", overview: "Acme", workType: "Writing"),
            ProjectRule(match: "acme*", overview: "Acme", workType: "Coding"),
            ProjectRule(match: "notes", overview: "Personal", workType: "Writing"),
        ] + defaults
        check(ProjectCategories.tag(for: "Acme", rules: rules) == acme, "folder names match case-insensitively")
        check(ProjectCategories.tag(for: "acme-api", rules: rules) == acme, "a prefix rule covers sibling folders")
        check(ProjectCategories.tag(for: "acme-docs", rules: rules) == ProjectTag(overview: "Acme", workType: "Writing"),
              "an earlier, more specific rule wins over a later prefix rule")
        check(ProjectCategories.tag(for: "notes-archive", rules: rules) == unmatched,
              "an exact rule does not match a longer name that starts with it")
        check(ProjectCategories.tag(for: "scratch sessions", rules: rules)
              == ProjectTag(overview: "Scratch", workType: "Unsorted"), "defaults still apply after the user's rules")
        check(ProjectCategories.tag(for: "anything",
                                    rules: [ProjectRule(match: "*", overview: "All", workType: "Coding")]).overview == "All",
              "a bare * rule matches every folder")
        check(ProjectCategories.tag(for: "Scratch sessions",
                                    rules: [ProjectRule(match: "scratch*", overview: "Sandbox", workType: "Research")] + defaults)
              == ProjectTag(overview: "Sandbox", workType: "Research"), "user rules listed first override the defaults")

        // overrides.json
        let decoded = try! JSONDecoder().decode(UserOverrides.self, from: Data("""
        {"projectRules":[{"match":"notes","overview":"Personal","workType":"Writing"}],
         "planOverrides":{"someone@example.test":"Max 20x"}}
        """.utf8))
        check(decoded.projectRules == [ProjectRule(match: "notes", overview: "Personal", workType: "Writing")],
              "overrides.json project rules decode")
        check(decoded.planOverrides == ["someone@example.test": "Max 20x"], "overrides.json plan corrections decode")
        let partial = try! JSONDecoder().decode(UserOverrides.self, from: Data(#"{"planOverrides":{}}"#.utf8))
        check(partial.projectRules == nil, "either section may be left out")
        check(UserOverrides.load(from: URL(fileURLWithPath: "/nonexistent/ai-meter-overrides.json")).planOverrides == nil,
              "a missing overrides file means no corrections")

        check(decoded.problem == nil, "a fully valid file reports no problem")
        let lossy = try! JSONDecoder().decode(UserOverrides.self, from: Data("""
        {"projectRules":[{"match":"notes","overview":"Personal"},{"match":"acme*","overview":"Acme","workType":"Coding"}],
         "planOverrides":{"someone@example.test":"Max 20x"}}
        """.utf8))
        check(lossy.projectRules == [ProjectRule(match: "acme*", overview: "Acme", workType: "Coding")],
              "a rule missing a field is skipped and the valid ones still apply")
        check(lossy.planOverrides?["someone@example.test"] == "Max 20x", "plan corrections survive a skipped rule")
        check(lossy.problem?.contains("1 project rule was skipped") == true, "the skipped rule is reported, not silent")
        let wrongShape = try! JSONDecoder().decode(UserOverrides.self, from: Data(#"{"planOverrides":["Max 20x"]}"#.utf8))
        check(wrongShape.planOverrides == nil && wrongShape.problem?.contains("planOverrides") == true,
              "a malformed section is reported")
        let unreadable = FileManager.default.temporaryDirectory.appendingPathComponent("ai-meter-overrides-\(UUID().uuidString).json")
        try! Data("{ not json".utf8).write(to: unreadable)
        let broken = UserOverrides.load(from: unreadable)
        try? FileManager.default.removeItem(at: unreadable)
        check(broken.projectRules == nil && broken.problem?.contains("could not be read") == true,
              "an unreadable file applies nothing and says so")

        check(ProjectCategories.tag(for: "acme-api", rules: [ProjectRule(match: " acme* ", overview: "Acme", workType: "Coding")])
              == acme, "stray spaces around a pattern are ignored")

        let overrides = UserOverrides(planOverrides: ["someone@example.test": "Max 20x"])
        check(overrides.plan(reported: "Max 5x", email: "SomeOne@Example.test") == "Max 20x (set manually)",
              "the correction applies to the email regardless of case and is marked as set manually")
        check(overrides.plan(reported: nil, email: "someone@example.test") == "Max 20x (set manually)",
              "a correction for a sign-in that reports no plan is still marked as set manually")
        let duplicates = UserOverrides(planOverrides: ["A@example.test": "Pro", "a@example.test": "Max 20x", "a@EXAMPLE.test": "Max 5x"])
        check(duplicates.plan(reported: nil, email: "a@example.test") == "Max 20x (set manually)", "an exact-case key wins")
        check(duplicates.plan(reported: nil, email: "A@EXAMPLE.TEST") == "Pro (set manually)",
              "otherwise the first key in sorted order wins, independent of dictionary order")
        check(overrides.plan(reported: "Max 5x", email: "other@example.test") == "Max 5x",
              "other sign-ins keep the plan they report")
        check(overrides.plan(reported: "Max 5x", email: nil) == "Max 5x", "no email keeps the reported plan")

        check(ActivitySplit.allCases.map(\.title) == ["Models", "Projects", "Category", "Work type"],
              "split options in the order the picker shows them")
        check(Set(ActivitySplit.allCases.map(\.rawValue)).count == ActivitySplit.allCases.count,
              "split raw values stay distinct for storage")

        // Rule validation: blank fields and labels the chart reserves are skipped and reported; fields are trimmed.
        let validated = try! JSONDecoder().decode(UserOverrides.self, from: Data("""
        {"projectRules":[
          {"match":"  ","overview":"Acme","workType":"Coding"},
          {"match":"acme*","overview":" ","workType":"Coding"},
          {"match":"acme*","overview":"Other","workType":"Coding"},
          {"match":"acme*","overview":"Acme","workType":"unattributed"},
          {"match":"acme*","overview":"Acme","workType":"remainder/claude/x"},
          {"match":" notes ","overview":" Personal ","workType":" Writing "}]}
        """.utf8))
        check(validated.projectRules == [ProjectRule(match: "notes", overview: "Personal", workType: "Writing")],
              "only the valid rule survives, with its fields trimmed")
        check(validated.problem?.contains("5 project rules were skipped") == true, "every rejected rule is counted")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ai-meter-overrides-dir-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let unopenable = UserOverrides.load(from: directory)
        try? FileManager.default.removeItem(at: directory)
        check(unopenable.problem?.contains("could not be opened") == true, "an existing path that cannot be opened is reported, not treated as missing")

        // Marking is idempotent: a correction replaces the reported plan, and a marker typed into the file is not doubled.
        check(UserOverrides(planOverrides: ["someone@example.test": "Max 20x"])
                .plan(reported: "Max 20x (set manually)", email: "someone@example.test") == "Max 20x (set manually)",
              "a peer's already-corrected plan is marked once")
        check(UserOverrides(planOverrides: ["someone@example.test": "Pro (set manually)"])
                .plan(reported: nil, email: "someone@example.test") == "Pro (set manually)",
              "a marker written into overrides.json is not doubled")
        check(basePlan("Pro (set manually)") == "Pro" && basePlan("Max 20x") == "Max 20x" && basePlan(nil) == nil,
              "basePlan strips only the manual marker")

        // Blank plan corrections never replace a real tier.
        let blankPlans = try! JSONDecoder().decode(UserOverrides.self, from: Data("""
        {"planOverrides":{"blank@example.test":"","spaces@example.test":"   ","someone@example.test":" Max 20x "}}
        """.utf8))
        check(blankPlans.planOverrides == ["someone@example.test": "Max 20x"], "blank plans are dropped and values trimmed")
        check(blankPlans.problem?.contains("2 plan corrections were skipped") == true, "blank plans are reported")
        check(blankPlans.plan(reported: "Max 5x", email: "blank@example.test") == "Max 5x", "a skipped blank keeps the reported plan")
        check(UserOverrides(planOverrides: ["blank@example.test": "  "]).plan(reported: "Max 5x", email: "blank@example.test") == "Max 5x",
              "a blank correction set in code also keeps the reported plan")
        check(UserOverrides(planOverrides: ["marker@example.test": " (set manually)"])
                .plan(reported: "Pro", email: "marker@example.test") == "Pro",
              "a correction that is only the marker is blank too")

        // Sections: largest first, ties by name, unmatched last; rows likewise.
        let projects: [(name: String, tokens: Int64)] = [
            ("zeta", 50), ("acme-web", 30), ("acme-api", 30), ("notes", 80), ("Scratch sessions", 10), ("beta", 50),
        ]
        let sections = ProjectCategories.sections(projects, byWorkType: false, rules: rules)
        check(sections.map(\.title) == ["Personal", "Acme", "Scratch", "Other projects"],
              "categories by total (Personal 80, Acme 60, Scratch 10) with unmatched last despite its 100 tokens")
        check(sections[1].rows.map(\.name) == ["acme-api", "acme-web"], "equal-token rows order by name")
        check(sections.last?.rows.map(\.name) == ["beta", "zeta"], "unmatched folders, ties by name")
        check(sections.reduce(0) { $0 + $1.tokens } == 250, "every project lands in exactly one section")
        let typed = ProjectCategories.sections(projects, byWorkType: true, rules: rules)
        check(typed.map(\.title) == ["Writing", "Coding", "Unsorted"], "work-type sections with Unsorted last")
        check(ProjectCategories.sections([("x", 1), ("y", 1)], byWorkType: false,
                                         rules: [ProjectRule(match: "x", overview: "B", workType: "Coding"),
                                                 ProjectRule(match: "y", overview: "A", workType: "Coding")]).map(\.title) == ["A", "B"],
              "equal-token sections order by title")

        let duplicateRules = [
            ProjectRule(match: "acme*", overview: "Acme", workType: "Coding"),
            ProjectRule(match: "notes", overview: " acme ", workType: " coding "),
        ]
        let duplicated: [(name: String, tokens: Int64)] = [("acme-api", 10), (" ACME-API ", 20), ("notes", 5)]
        let consolidated = ProjectCategories.sections(duplicated, byWorkType: false, rules: duplicateRules)
        check(consolidated.count == 1 && consolidated[0].title == "Acme", "equivalent category labels form one section")
        check(consolidated[0].rows.count == 2 && consolidated[0].rows[0].tokens == 30,
              "duplicate folder identities form one row with the sum of their usage")
        check(consolidated[0].tokens == 35, "consolidation preserves every usage contribution")
        check(consolidated == ProjectCategories.sections(duplicated.reversed(), byWorkType: false, rules: duplicateRules),
              "consolidated names and row order do not depend on input order")
        check(ProjectCategories.sections(duplicated, byWorkType: true, rules: duplicateRules).map(\.title) == ["Coding"],
              "equivalent work type labels form one section")
        check(ProjectCategories.tag(for: "notes", rules: duplicateRules).overview == "Acme",
              "chart labels use the same canonical category as the sections")
        check(ProjectCategories.sections([("acme-api", 1), ("acme-api-worktree", 2)], byWorkType: false, rules: duplicateRules)[0].rows.count == 2,
              "different folder names are kept distinct without an explicit alias")

        let unmatchedAliases = [ProjectRule(match: "x", overview: "OTHER PROJECTS", workType: " unsorted ")]
        check(ProjectCategories.sections([("x", 1), ("unknown", 2)], byWorkType: false, rules: unmatchedAliases).count == 1,
              "explicit unmatched label variants consolidate with the fallback section")
        check(ProjectCategories.sections([("x", 1), ("unknown", 2)], byWorkType: true, rules: unmatchedAliases).count == 1,
              "Unsorted variants consolidate with the fallback work type")

        func preferences(_ saved: [String: Any]) -> UserDefaults {
            let suite = UserDefaults(suiteName: "project-categories-\(UUID().uuidString)")!
            for (key, value) in saved { suite.set(value, forKey: key) }
            ActivitySplit.migrate(suite)
            return suite
        }
        check(preferences(["spreadShowsProjects": true]).string(forKey: "activitySplit") == "projects",
              "a saved Projects choice from the old switch carries over")
        check(preferences(["spreadShowsProjects": false]).object(forKey: "activitySplit") == nil,
              "the old Models choice needs nothing saved")
        check(preferences(["spreadShowsProjects": true, "activitySplit": "category"]).string(forKey: "activitySplit") == "category",
              "a choice already made in the new picker is kept")

        print("ProjectCategoriesTests passed: \(checks) checks")
    }
}
