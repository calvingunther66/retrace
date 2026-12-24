import Foundation

/// Decides which `.failed` frames the idle-time backlog recovery may requeue.
///
/// The recovery exists for frames that failed for a passing reason (mostly while the OCR circuit
/// breaker was open). Some frames can never be read, though, such as one whose video lost its last
/// frame. Without a limit those were requeued on every rotation for as long as the app ran:
/// about a hundred frames, retried more than 170 times each, dominating CPU time and the log.
struct FailedBacklogRetryPolicy: Sendable {
    let maxAttemptsPerFrame: Int
    let activeCooldown: TimeInterval
    /// Used once a whole rotation through the failed frames found nothing left to retry.
    let exhaustedCooldown: TimeInterval

    private var attempts: [Int64: Int] = [:]
    private var claimedSinceRotationStart = false
    private(set) var cooldown: TimeInterval

    init(maxAttemptsPerFrame: Int, activeCooldown: TimeInterval, exhaustedCooldown: TimeInterval) {
        self.maxAttemptsPerFrame = max(0, maxAttemptsPerFrame)
        self.activeCooldown = activeCooldown
        self.exhaustedCooldown = max(activeCooldown, exhaustedCooldown)
        self.cooldown = activeCooldown
    }

    /// The frames from `frameIDs` that still have an attempt left, each charged one.
    mutating func claim(from frameIDs: [Int64]) -> [Int64] {
        let eligible = frameIDs.filter { attempts[$0, default: 0] < maxAttemptsPerFrame }
        guard !eligible.isEmpty else { return [] }
        for frameID in eligible {
            attempts[frameID, default: 0] += 1
        }
        claimedSinceRotationStart = true
        cooldown = activeCooldown
        return eligible
    }

    /// Call when the rotation reaches the end of the failed frames and wraps around.
    mutating func completeRotation() {
        cooldown = claimedSinceRotationStart ? activeCooldown : exhaustedCooldown
        claimedSinceRotationStart = false
    }

    /// Forgets past attempts. Used when OCR itself was broken, so failures say nothing about the frame.
    mutating func reset() {
        attempts.removeAll()
        claimedSinceRotationStart = false
        cooldown = activeCooldown
    }
}
