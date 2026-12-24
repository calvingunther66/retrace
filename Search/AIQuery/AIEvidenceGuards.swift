import Foundation
import Shared

// MARK: - Limits

/// Time and concurrency limits for the full-text queries behind one Ask-AI retrieval.
///
/// A single question fans out into many FTS queries (per facet: up to 5 recency windows x 3 relaxation tiers x
/// scoped/unscoped, plus the learned-phrase query), each of which can take seconds on a large index, so the
/// *number* of queries matters as much as the slowest one. `totalBudget` caps the whole retrieval; `queryTimeout`
/// caps any single query.
public struct AIEvidenceLimits: Sendable, Equatable {
    public var queryTimeout: Duration
    public var totalBudget: Duration

    public init(queryTimeout: Duration, totalBudget: Duration) {
        self.queryTimeout = queryTimeout
        self.totalBudget = totalBudget
    }

    /// Measured on a synthetic 200k-frame FTS5 corpus (see local/docs notes): typical OR-prefix queries take
    /// 0.05-0.5 s and the worst short-prefix query ~2 s, so 6 s only trips on genuinely pathological queries.
    public static let `default` = AIEvidenceLimits(queryTimeout: .seconds(6), totalBudget: .seconds(20))
}

/// What the deadline machinery did during one retrieval, so "timed out" is never mistaken for "no matches".
public struct AIRetrievalHealth: Sendable, Equatable {
    public var queriesRun = 0
    /// Queries abandoned because they ran past `queryTimeout` (or the budget remaining when they started).
    public var timedOutQueries = 0
    /// Queries never started because the retrieval had already timed out or spent its budget.
    public var skippedQueries = 0
    public var budgetExhausted = false
    /// Queries that failed for a reason other than a timeout (treated as "no result", as before).
    public var failedQueries = 0
    public var queryTimeoutMs: Int
    public var totalBudgetMs: Int

    public init(queryTimeoutMs: Int = 0, totalBudgetMs: Int = 0) {
        self.queryTimeoutMs = queryTimeoutMs
        self.totalBudgetMs = totalBudgetMs
    }

    /// The search stopped early, so an empty result is inconclusive.
    public var isDegraded: Bool { timedOutQueries > 0 || skippedQueries > 0 || budgetExhausted }

    func merged(with other: AIRetrievalHealth) -> AIRetrievalHealth {
        var out = self
        out.queriesRun += other.queriesRun
        out.timedOutQueries += other.timedOutQueries
        out.skippedQueries += other.skippedQueries
        out.budgetExhausted = budgetExhausted || other.budgetExhausted
        out.failedQueries += other.failedQueries
        out.queryTimeoutMs = max(queryTimeoutMs, other.queryTimeoutMs)
        out.totalBudgetMs = max(totalBudgetMs, other.totalBudgetMs)
        return out
    }
}

// MARK: - Concurrency gate

/// Process-wide cap on evidence FTS queries in flight.
///
/// `AppCoordinator` and the CLI build a new `AIEvidenceRetriever` per question, and `FTSManager` serialises every
/// query on one actor, so without a shared gate a few overlapping Ask runs (UI + deeplink + refinement) queue
/// dozens of heavy queries in front of the user's own search. A permit is held until the underlying query
/// *actually returns*, not until a caller gave up on it, so abandoned (timed-out) queries keep counting against the cap.
public actor AIEvidenceSearchGate {
    public static let shared = AIEvidenceSearchGate(limit: 2)

    private struct Waiter {
        let id: Int
        let continuation: CheckedContinuation<Void, Error>
    }

    private let limit: Int
    private var active = 0
    private var waiters: [Waiter] = []
    private var nextWaiterID = 0

    public init(limit: Int) {
        self.limit = max(1, limit)
    }

    public var inFlight: Int { active }
    public var queued: Int { waiters.count }

    /// Waits for a permit. Throws `SearchError.timeout` if none frees up within `waitUpTo`, or `CancellationError`.
    public func acquire(waitUpTo: Duration, operation: String = "evidence search slot") async throws {
        if active < limit {
            active += 1
            return
        }

        let id = nextWaiterID
        nextWaiterID += 1
        let waitMs = Self.milliseconds(waitUpTo)

        let timer = Task { [weak self] in
            do { try await Task.sleep(for: waitUpTo) } catch { return }
            await self?.expireWaiter(id: id, error: SearchError.timeout(operation: operation, afterMs: waitMs))
        }
        defer { timer.cancel() }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                waiters.append(Waiter(id: id, continuation: continuation))
            }
        } onCancel: { [weak self] in
            Task { await self?.expireWaiter(id: id, error: CancellationError()) }
        }
    }

    public func release() {
        if !waiters.isEmpty {
            // Hand the permit straight to the oldest waiter; `active` is unchanged.
            waiters.removeFirst().continuation.resume()
        } else if active > 0 {
            active -= 1
        }
    }

    private func expireWaiter(id: Int, error: Error) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: error)
    }

    static func milliseconds(_ d: Duration) -> Int {
        let c = d.components
        return Int(c.seconds) * 1000 + Int(c.attoseconds / 1_000_000_000_000_000)
    }
}

// MARK: - Deadline race

/// Runs `work` and gives the caller its result, or `SearchError.timeout` at the deadline, whichever comes first.
///
/// This is a completion-cancelled timer, not an interrupt: the work keeps running after the caller is released
/// (actor-isolated SQLite calls cannot be preempted from outside the actor), `onSettled` runs when it finally
/// returns, and the timer is cancelled the moment the work settles. It cannot touch any database connection, so
/// it can never abort a query that belongs to someone else.
enum AIDeadlineRace {
    private final class State<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, Error>?
        private var pending: Result<T, Error>?
        private var finished = false
        private var timer: Task<Void, Never>?

        func install(_ continuation: CheckedContinuation<T, Error>) {
            lock.lock()
            if let pending {
                lock.unlock()
                continuation.resume(with: pending)
                return
            }
            self.continuation = continuation
            lock.unlock()
        }

        func setTimer(_ task: Task<Void, Never>) {
            lock.lock()
            if finished {
                lock.unlock()
                task.cancel()
                return
            }
            timer = task
            lock.unlock()
        }

        func finish(_ result: Result<T, Error>) {
            lock.lock()
            guard !finished else { lock.unlock(); return }
            finished = true
            let continuation = self.continuation
            self.continuation = nil
            if continuation == nil { pending = result }
            let timer = self.timer
            self.timer = nil
            lock.unlock()
            timer?.cancel()
            continuation?.resume(with: result)
        }
    }

    static func run<T: Sendable>(
        timeout: Duration,
        operation: String,
        work: @escaping @Sendable () async throws -> T,
        onSettled: @escaping @Sendable () async -> Void = {}
    ) async throws -> T {
        let state = State<T>()
        let timeoutMs = AIEvidenceSearchGate.milliseconds(timeout)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
                state.install(continuation)

                // Detached on purpose: the worker must outlive the caller if the caller gives up.
                Task.detached(priority: Task.currentPriority) {
                    do {
                        state.finish(.success(try await work()))
                    } catch {
                        state.finish(.failure(error))
                    }
                    await onSettled()
                }

                let timer = Task.detached(priority: Task.currentPriority) {
                    do { try await Task.sleep(for: timeout) } catch { return }
                    state.finish(.failure(SearchError.timeout(operation: operation, afterMs: timeoutMs)))
                }
                state.setTimer(timer)
            }
        } onCancel: {
            state.finish(.failure(CancellationError()))
        }
    }
}
