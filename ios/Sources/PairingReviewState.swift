import Foundation

/// One candidate per scan generation. A late camera callback cannot replace a pasted preview.
struct PairingReviewState {
    private(set) var generation = UUID()
    private(set) var accepting = true
    private(set) var code: PhonePairingCode?
    private(set) var error: String?

    @discardableResult mutating func receive(_ text: String, generation: UUID) -> Bool {
        guard accepting, generation == self.generation else { return false }
        accepting = false
        do { code = try PhonePairingCode.parse(text) }
        catch { self.error = PhonePairingFailure.invalidCode.localizedDescription }
        return true
    }

    mutating func clear() { generation = UUID(); accepting = false; code = nil; error = nil }
}
