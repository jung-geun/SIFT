import Foundation

/// Bounds an await that may not honor cancellation (for example a CoreML predict
/// that never returns). Unlike `withTaskGroup`, the caller resumes at the deadline
/// even if the operation is still running; its late result is discarded.
nonisolated enum AsyncDeadline {
    struct Expired: Error, Equatable {}

    private final class ResumeGate: @unchecked Sendable {
        private let lock = NSLock()
        private var claimed = false

        func claim() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !claimed else { return false }
            claimed = true
            return true
        }
    }

    /// Resumes at the deadline or when the caller is cancelled, whichever comes first;
    /// either way the operation is cancelled and its late result is discarded.
    static func run<T: Sendable>(
        _ limit: Duration,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let gate = ResumeGate()
        let box = WorkBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
                let work = Task {
                    do {
                        let value = try await operation()
                        if gate.claim() { continuation.resume(returning: value) }
                    } catch {
                        if gate.claim() { continuation.resume(throwing: error) }
                    }
                    // Finished first: stop the deadline timer so it does not sleep out the full limit.
                    box.cancelTimer()
                }
                let timer = Task {
                    do { try await Task.sleep(for: limit) }
                    catch { return }
                    if gate.claim() {
                        work.cancel()
                        continuation.resume(throwing: Expired())
                    }
                }
                box.set(work, timer: timer, resume: { if gate.claim() { continuation.resume(throwing: CancellationError()) } })
            }
        } onCancel: {
            box.cancel()
        }
    }

    /// Bridges the cancellation handler to work created inside the continuation body.
    private final class WorkBox: @unchecked Sendable {
        private let lock = NSLock()
        private var work: Task<Void, Never>?
        private var timer: Task<Void, Never>?
        private var resume: (() -> Void)?
        private var cancelled = false
        private var timerCancelled = false

        func set(_ work: Task<Void, Never>, timer: Task<Void, Never>, resume: @escaping () -> Void) {
            lock.lock()
            let alreadyCancelled = cancelled
            let stopTimer = timerCancelled || alreadyCancelled
            if !alreadyCancelled { self.work = work; self.resume = resume }
            if !stopTimer { self.timer = timer }
            lock.unlock()
            if stopTimer { timer.cancel() }
            if alreadyCancelled { work.cancel(); resume() }
        }

        func cancelTimer() {
            lock.lock()
            timerCancelled = true
            let timer = self.timer
            self.timer = nil
            lock.unlock()
            timer?.cancel()
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let work = self.work, resume = self.resume, timer = self.timer
            self.work = nil; self.resume = nil; self.timer = nil
            lock.unlock()
            timer?.cancel()
            work?.cancel()
            resume?()
        }
    }
}

/// Set once an awaiting caller stops accepting progress from a detached operation.
nonisolated final class PassFlag: @unchecked Sendable {
    var value = false
}
