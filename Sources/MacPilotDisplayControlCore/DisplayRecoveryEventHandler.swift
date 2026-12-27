import Foundation

/// Builds DispatchSource callbacks that only enqueue their Sendable operation.
/// The callback itself is constructed without inheriting an actor context.
public enum DisplayRecoveryEventHandler {
    /// A conflicting shortcut can disappear while the agent stays alive.
    /// Retry only the failed registration, with no work after success.
    @MainActor public static func retryRegistration(
        interval: Duration = .seconds(5),
        register: () -> Bool
    ) async -> Bool {
        while !Task.isCancelled {
            do { try await Task.sleep(for: interval) } catch { return false }
            guard !Task.isCancelled else { return false }
            if register() { return true }
        }
        return false
    }

    public nonisolated static func enqueue(
        on queue: DispatchQueue,
        operation: @escaping @Sendable () -> Void
    ) -> @Sendable () -> Void {
        { queue.async(execute: operation) }
    }
}
