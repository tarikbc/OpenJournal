import Foundation

/// Waits for a task, but not longer than a limit.
enum Deadline {
    /// The value of `task` when it comes within `limit`; nil when the limit passes first (`task` keeps running).
    /// Cancelling the caller cancels `task`.
    static func value<Value: Sendable>(of task: Task<Value, Never>, within limit: Duration) async -> Value? {
        let once = Once()
        let timer = Task { try? await Task.sleep(for: limit) }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Value?, Never>) in
                Task {
                    await timer.value
                    if once.claim() { continuation.resume(returning: nil) }
                }
                Task {
                    let value = await task.value
                    timer.cancel()
                    if once.claim() { continuation.resume(returning: value) }
                }
            }
        } onCancel: {
            task.cancel()
            timer.cancel()
        }
    }
}
