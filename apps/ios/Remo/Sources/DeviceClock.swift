// Recovers the time of location samples recorded while the device clock was
// wrong (docs/device-clock.md). A port of apps/web/src/device-clock.ts; it
// must produce shared/fixtures/clock/cases.expected.json.

/// Below this difference the device clock is trusted and a record is left alone.
let clockJumpThresholdMs: Int64 = 60_000

struct ClockSample: Equatable {
    let id: String
    /// What the device clock said when the fix was taken (UTC ms).
    let deviceStartedAt: Int64
    /// Boot session: monotonic times are only comparable within one.
    let boot: String
    /// Monotonic time of the fix in its boot session (ms since boot, includes sleep).
    let monoMs: Int64
}

struct ClockAnchor: Equatable {
    let boot: String
    let monoMs: Int64
    /// Server time (UTC ms) at monoMs.
    let serverMs: Int64
}

enum ClockBasis: String {
    case anchored, inferred, device
}

struct CorrectedTime: Equatable {
    let id: String
    /// The time to store as startedAt.
    let startedAt: Int64
    let basis: ClockBasis
}

/// The lower of the two middle values for an even count.
private func median(_ values: [Int64]) -> Int64 {
    values.sorted()[(values.count - 1) / 2]
}

private func chooseTime(_ sample: ClockSample, _ estimate: Int64) -> Int64 {
    abs(estimate - sample.deviceStartedAt) < clockJumpThresholdMs ? sample.deviceStartedAt : estimate
}

/// The anchor whose monotonic time is closest to monoMs; the later one on a tie.
func nearestAnchor(_ anchors: [ClockAnchor], monoMs: Int64) -> ClockAnchor? {
    var best: ClockAnchor?
    for anchor in anchors {
        guard let current = best else {
            best = anchor
            continue
        }
        let distance = abs(anchor.monoMs - monoMs)
        let bestDistance = abs(current.monoMs - monoMs)
        if distance < bestDistance || (distance == bestDistance && anchor.monoMs > current.monoMs) { best = anchor }
    }
    return best
}

/// The time of one sample from an anchor of its own boot session.
func anchoredTime(_ sample: ClockSample, _ anchor: ClockAnchor) -> Int64 {
    chooseTime(sample, sample.monoMs + (anchor.serverMs - anchor.monoMs))
}

/// The string order of the reference implementation (UTF-16 code units).
private func precedes(_ first: String, _ second: String) -> Bool {
    first.utf16.lexicographicallyPrecedes(second.utf16)
}

private func byMonotonicTime(_ first: ClockSample, _ second: ClockSample) -> Bool {
    first.monoMs != second.monoMs ? first.monoMs < second.monoMs : precedes(first.id, second.id)
}

private func inferBoot(_ samples: [ClockSample]) -> [CorrectedTime] {
    let ordered = samples.sorted(by: byMonotonicTime)
    var segments: [[ClockSample]] = []
    var previousOffset: Int64?
    for sample in ordered {
        let offset = sample.deviceStartedAt - sample.monoMs
        if previousOffset.map({ abs(offset - $0) >= clockJumpThresholdMs }) ?? true { segments.append([]) }
        segments[segments.count - 1].append(sample)
        previousOffset = offset
    }
    if segments.count <= 1 {
        return ordered.map { CorrectedTime(id: $0.id, startedAt: $0.deviceStartedAt, basis: .device) }
    }
    func span(_ segment: [ClockSample]) -> Int64 { segment[segment.count - 1].monoMs - segment[0].monoMs }
    // Later segments come later in the list, so >= keeps the later one on a full tie.
    var reference = segments[0]
    for segment in segments.dropFirst() {
        if span(segment) > span(reference) || (span(segment) == span(reference) && segment.count >= reference.count) { reference = segment }
    }
    let referenceOffset = median(reference.map { $0.deviceStartedAt - $0.monoMs })
    return ordered.map { CorrectedTime(id: $0.id, startedAt: chooseTime($0, $0.monoMs + referenceOffset), basis: .inferred) }
}

/// The time to store for each sample, by boot session: from the nearest server
/// anchor when the session has one, otherwise from the longest stretch in which
/// the device clock ran steadily against the monotonic clock.
/// Returns one result per sample, ordered by boot and then monotonic time.
func correctDeviceClock(_ samples: [ClockSample], anchors: [ClockAnchor]) -> [CorrectedTime] {
    let boots = Set(samples.map(\.boot)).sorted(by: precedes)
    return boots.flatMap { boot -> [CorrectedTime] in
        let bootSamples = samples.filter { $0.boot == boot }
        let bootAnchors = anchors.filter { $0.boot == boot }
        if bootAnchors.isEmpty { return inferBoot(bootSamples) }
        return bootSamples.sorted(by: byMonotonicTime).map { sample in
            CorrectedTime(id: sample.id, startedAt: anchoredTime(sample, nearestAnchor(bootAnchors, monoMs: sample.monoMs)!), basis: .anchored)
        }
    }
}
