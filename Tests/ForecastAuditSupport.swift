import Foundation
import Combine

// The focused runner links real quota/report/account/forecast implementations. Only
// unused external I/O boundaries and an unrelated view date label are replaced here.
// Any accidental request fails before touching a credential, cache, or provider.
enum ForecastAuditIOError: Error { case forbidden }
struct CodexClient {
    func readLimits() async throws -> Data { throw ForecastAuditIOError.forbidden }
}
struct ClaudeClient {
    func readUsage() async throws -> UsageReport { throw ForecastAuditIOError.forbidden }
}
struct CursorClient {
    func readUsage() async throws -> UsageReport { throw ForecastAuditIOError.forbidden }
}
struct AntigravityClient {
    func readUsage() async throws -> UsageReport { throw ForecastAuditIOError.forbidden }
}
enum ClaudeCredentials { static let configDirectory = URL(fileURLWithPath: "/nonexistent-forecast-audit") }
enum CursorSession { static let databaseURL = URL(fileURLWithPath: "/nonexistent-forecast-audit") }
enum LocalLogScanner { static let defaultCacheURL: URL? = nil }
func shortDay(_ key: DayKey) -> String { key }
