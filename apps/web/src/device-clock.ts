// Recovers the time of location samples recorded while the device clock was
// wrong (docs/device-clock.md). This is the reference implementation: the
// Android and iOS ports must produce shared/fixtures/clock/cases.expected.json.

/** Below this difference the device clock is trusted and a record is left alone. */
export const CLOCK_JUMP_THRESHOLD_MS = 60_000;

export type ClockSample = {
  id: string;
  /** What the device clock said when the fix was taken (UTC ms). */
  deviceStartedAt: number;
  /** Boot session: monotonic times are only comparable within one. */
  boot: string;
  /** Monotonic time of the fix in its boot session (ms since boot, includes sleep). */
  monoMs: number;
};

export type ClockAnchor = {
  boot: string;
  monoMs: number;
  /** Server time (UTC ms) at monoMs. */
  serverMs: number;
};

export type ClockBasis = "anchored" | "inferred" | "device";

export type CorrectedTime = {
  id: string;
  /** The time to store as startedAt. */
  startedAt: number;
  basis: ClockBasis;
};

/** The lower of the two middle values for an even count. */
function median(values: number[]): number {
  const sorted = [...values].sort((first, second) => first - second);
  return sorted[Math.floor((sorted.length - 1) / 2)];
}

function chooseTime(sample: ClockSample, estimate: number): number {
  return Math.abs(estimate - sample.deviceStartedAt) < CLOCK_JUMP_THRESHOLD_MS ? sample.deviceStartedAt : estimate;
}

/** The anchor whose monotonic time is closest to monoMs; the later one on a tie. */
export function nearestAnchor(anchors: ClockAnchor[], monoMs: number): ClockAnchor | undefined {
  let best: ClockAnchor | undefined;
  for (const anchor of anchors) {
    if (!best) {
      best = anchor;
      continue;
    }
    const distance = Math.abs(anchor.monoMs - monoMs);
    const bestDistance = Math.abs(best.monoMs - monoMs);
    if (distance < bestDistance || (distance === bestDistance && anchor.monoMs > best.monoMs)) best = anchor;
  }
  return best;
}

/** The time of one sample from an anchor of its own boot session. */
export function anchoredTime(sample: ClockSample, anchor: ClockAnchor): number {
  return chooseTime(sample, sample.monoMs + (anchor.serverMs - anchor.monoMs));
}

function byMonotonicTime(first: ClockSample, second: ClockSample): number {
  return first.monoMs - second.monoMs || (first.id < second.id ? -1 : first.id > second.id ? 1 : 0);
}

function inferBoot(samples: ClockSample[]): CorrectedTime[] {
  const ordered = [...samples].sort(byMonotonicTime);
  const segments: ClockSample[][] = [];
  let previousOffset: number | undefined;
  for (const sample of ordered) {
    const offset = sample.deviceStartedAt - sample.monoMs;
    if (previousOffset === undefined || Math.abs(offset - previousOffset) >= CLOCK_JUMP_THRESHOLD_MS) segments.push([]);
    segments[segments.length - 1].push(sample);
    previousOffset = offset;
  }
  if (segments.length <= 1) {
    return ordered.map((sample) => ({ id: sample.id, startedAt: sample.deviceStartedAt, basis: "device" }));
  }
  const span = (segment: ClockSample[]) => segment[segment.length - 1].monoMs - segment[0].monoMs;
  // Later segments come later in the list, so >= keeps the later one on a full tie.
  let reference = segments[0];
  for (const segment of segments.slice(1)) {
    if (span(segment) > span(reference) || (span(segment) === span(reference) && segment.length >= reference.length)) reference = segment;
  }
  const referenceOffset = median(reference.map((sample) => sample.deviceStartedAt - sample.monoMs));
  return ordered.map((sample) => ({ id: sample.id, startedAt: chooseTime(sample, sample.monoMs + referenceOffset), basis: "inferred" }));
}

/**
 * The time to store for each sample, by boot session: from the nearest server
 * anchor when the session has one, otherwise from the longest stretch in which
 * the device clock ran steadily against the monotonic clock.
 * Returns one result per sample, ordered by boot and then monotonic time.
 */
export function correctDeviceClock(samples: ClockSample[], anchors: ClockAnchor[]): CorrectedTime[] {
  const boots = [...new Set(samples.map((sample) => sample.boot))].sort();
  return boots.flatMap((boot) => {
    const bootSamples = samples.filter((sample) => sample.boot === boot);
    const bootAnchors = anchors.filter((anchor) => anchor.boot === boot);
    if (!bootAnchors.length) return inferBoot(bootSamples);
    return [...bootSamples].sort(byMonotonicTime).map((sample) => ({
      id: sample.id,
      startedAt: anchoredTime(sample, nearestAnchor(bootAnchors, sample.monoMs)!),
      basis: "anchored" as const,
    }));
  });
}
