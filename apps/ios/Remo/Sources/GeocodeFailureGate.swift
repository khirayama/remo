import Foundation

/// Remembers failed geocoder lookups for a short while.
///
/// Offline, CLGeocoder has nothing to answer with, and asking once per row
/// would make the timeline wait on timeouts. A coordinate that failed is
/// skipped until the retry interval passes or connectivity is restored.
struct GeocodeFailureGate {
    let retryInterval: TimeInterval
    private var retryAfter: [String: Date] = [:]

    init(retryInterval: TimeInterval = 60) {
        self.retryInterval = retryInterval
    }

    func shouldAttempt(_ key: String, now: Date = Date()) -> Bool {
        guard let retry = retryAfter[key] else { return true }
        return now >= retry
    }

    mutating func recordFailure(_ key: String, now: Date = Date()) {
        retryAfter[key] = now.addingTimeInterval(retryInterval)
    }

    mutating func recordSuccess(_ key: String) {
        retryAfter[key] = nil
    }

    mutating func reset() {
        retryAfter.removeAll()
    }
}
