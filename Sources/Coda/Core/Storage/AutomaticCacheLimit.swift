import Foundation

extension SettingsManager {
    /// Maximum byte size allowed for a single cached audio file, following
    /// the total storage budget: when the budget is enabled and the song
    /// cache counts toward it, one file may not exceed the budget limit;
    /// otherwise no per-file cap applies beyond the largest budget the
    /// user could set.
    func effectiveSingleAudioFileLimitMB() async -> Int {
        let policy = StorageBudgetController.shared.policy
        if policy.enabled, policy.included.contains(.musicCache) {
            return policy.limitMB
        }
        return StorageBudget.allowedMB.upperBound
    }
}
