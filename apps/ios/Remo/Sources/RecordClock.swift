import Foundation

/// The clocks the time correction needs besides the wall clock.
enum DeviceTime {
    /// Milliseconds since an arbitrary point of this boot. It keeps running
    /// during sleep and does not jump when the device clock is changed.
    static func monotonicMs() -> Int64 {
        Int64(clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1_000_000)
    }

    /// Identifies the boot [monotonicMs] counts from; nil when the system does
    /// not say, and records then carry no clock fields.
    static let bootSession: String? = {
        let name = "kern.bootsessionuuid"
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        let value = String(cString: buffer)
        return value.isEmpty ? nil : value
    }()
}

/// Turns an API response into a pair of this boot's monotonic time and the server's time.
enum ServerClock {
    /// A slower response could be off by more than five seconds.
    static let maxRoundTripMs: Int64 = 10_000

    private static let httpDate: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter
    }()

    static func serverMs(_ response: HTTPURLResponse) -> Int64? {
        // A response the URL cache may hand out again (a photo preview) carries
        // the time it was first sent.
        if let caching = response.value(forHTTPHeaderField: "Cache-Control"), caching.contains("max-age"), !caching.contains("no-store") { return nil }
        if let value = response.value(forHTTPHeaderField: "X-Remo-Server-Time"), let time = Int64(value), time > 0 { return time }
        // An API without the header: `Date` has whole seconds, so take the middle of the second.
        guard let value = response.value(forHTTPHeaderField: "Date"), let date = httpDate.date(from: value) else { return nil }
        return date.millisecondsSince1970 + 500
    }

    static func anchor(boot: String, sentMonoMs: Int64, receivedMonoMs: Int64, response: HTTPURLResponse) -> ClockAnchor? {
        let roundTrip = receivedMonoMs - sentMonoMs
        guard roundTrip >= 0, roundTrip <= maxRoundTripMs, let serverMs = serverMs(response) else { return nil }
        return ClockAnchor(boot: boot, monoMs: sentMonoMs + roundTrip / 2, serverMs: serverMs)
    }
}

extension AppConfig {
    /// Every API request goes through here, so each answer can anchor this
    /// boot's monotonic time to the server's clock.
    static func data(for request: URLRequest, database: LogDatabase = .shared) async throws -> (Data, URLResponse) {
        let sent = DeviceTime.monotonicMs()
        let result = try await session.data(for: request)
        let received = DeviceTime.monotonicMs()
        if let boot = DeviceTime.bootSession, let response = result.1 as? HTTPURLResponse,
           let anchor = ServerClock.anchor(boot: boot, sentMonoMs: sent, receivedMonoMs: received, response: response) {
            database.addClockAnchor(anchor)
        }
        return result
    }
}

extension Date {
    var millisecondsSince1970: Int64 { Int64((timeIntervalSince1970 * 1000).rounded()) }
}

/// Which records get another time, and which time (docs/DEVICE-CLOCK.md).
enum RecordClock {
    struct Record: Equatable {
        let entry: LogEntry
        let pendingUpload: Bool
    }

    struct Rewrite: Equatable {
        let before: LogEntry
        let after: LogEntry

        var shiftMs: Int64 { abs(after.startedAt.millisecondsSince1970 - before.startedAt.millisecondsSince1970) }
    }

    /// A record as it is stored when captured: corrected right away when this
    /// boot already has an anchor, otherwise with the device's time for now.
    static func captured(_ entry: LogEntry, boot: String, monoMs: Int64, anchors: [ClockAnchor]) -> LogEntry {
        var stamped = entry
        stamped.clockBoot = boot
        stamped.clockMonoMs = monoMs
        guard let sample = sample(stamped), let anchor = nearestAnchor(anchors.filter { $0.boot == boot }, monoMs: monoMs) else { return stamped }
        return applying(anchoredTime(sample, anchor), basis: .anchored, to: stamped)
    }

    /// A time that was never settled may be solved again; one the server
    /// already holds stays, or its old copy would remain as a duplicate.
    static func isRewritable(_ record: Record) -> Bool {
        record.pendingUpload && sample(record.entry) != nil && (record.entry.clockBasis == nil || record.entry.clockBasis == .inferred)
    }

    /// The records to store differently. Every record with clock fields counts
    /// as evidence for its boot; only the rewritable ones are returned, and
    /// only when their time or basis changes.
    static func rewrites(_ records: [Record], anchors: [ClockAnchor]) -> [Rewrite] {
        let results = correctDeviceClock(records.compactMap { sample($0.entry) }, anchors: anchors)
        let solved = Dictionary(results.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return records.filter(isRewritable).compactMap { record in
            guard let result = solved[record.entry.id] else { return nil }
            let next = applying(result.startedAt, basis: result.basis, to: record.entry)
            return next == record.entry ? nil : Rewrite(before: record.entry, after: next)
        }
    }

    /// The diagnostics line for a correction pass; nil when no time moved.
    static func summary(_ rewrites: [Rewrite]) -> String? {
        let moved = rewrites.filter { $0.shiftMs > 0 }
        guard let largest = moved.map(\.shiftMs).max() else { return nil }
        let counts = [ClockBasis.anchored, .inferred, .device]
            .map { basis in "\(basis.rawValue)=\(moved.filter { $0.after.clockBasis == basis }.count)" }
            .joined(separator: " ")
        return "clock_corrected count=\(moved.count) maxShiftMs=\(largest) \(counts)"
    }

    private static func sample(_ entry: LogEntry) -> ClockSample? {
        guard let boot = entry.clockBoot, let monoMs = entry.clockMonoMs else { return nil }
        return ClockSample(id: entry.id, deviceStartedAt: (entry.deviceStartedAt ?? entry.startedAt).millisecondsSince1970, boot: boot, monoMs: monoMs)
    }

    private static func applying(_ startedAt: Int64, basis: ClockBasis, to entry: LogEntry) -> LogEntry {
        let device = entry.deviceStartedAt ?? entry.startedAt
        var next = entry
        // An unchanged time keeps the device's value exactly, without rounding.
        if startedAt == device.millisecondsSince1970 {
            next.startedAt = device
            next.deviceStartedAt = nil
        } else {
            next.startedAt = Date(timeIntervalSince1970: Double(startedAt) / 1000)
            next.deviceStartedAt = device
        }
        next.clockBasis = basis
        return next
    }
}
