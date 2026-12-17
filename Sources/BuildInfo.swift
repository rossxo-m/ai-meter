import Foundation

/// Build identity is separate from the release version; unavailable provenance stays explicit.
enum BuildInfo {
    static var metadata: [String: Any] { metadata(info: Bundle.main.infoDictionary ?? [:]) }

    static func metadata(info: [String: Any]) -> [String: Any] {
        let commit = info["AIMeterSourceCommit"] as? String
        let validCommit = commit.flatMap { value in
            value.count == 40 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } ? value : nil
        }
        let dirty = (info["AIMeterSourceDirty"] as? String).flatMap { value -> Bool? in
            value == "true" ? true : value == "false" ? false : nil
        }
        return ["source_commit": validCommit as Any? ?? NSNull(),
                "source_dirty": dirty as Any? ?? NSNull(),
                "built_at": info["AIMeterBuiltAt"] as? String ?? "unknown",
                "profile": info["AIMeterBuildProfile"] as? String ?? "unknown"]
    }

    static var summary: String {
        let data = metadata
        let commit = (data["source_commit"] as? String).map { String($0.prefix(8)) } ?? "Unknown source"
        let suffix = (data["source_dirty"] as? Bool) == true ? " · modified source" : ""
        return commit + suffix + " · " + (data["profile"] as? String ?? "unknown")
    }
}
