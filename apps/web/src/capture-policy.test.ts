import { describe, expect, it } from "vitest";
import { captureDecision, isFreshFix, isStationary, CaptureSample } from "./capture-policy";

function sample(receivedAt: number, overrides: Partial<CaptureSample> = {}): CaptureSample {
  return {
    receivedAt,
    latitude: 35.6812,
    longitude: 139.7671,
    speedMps: 0.2,
    accuracyMeters: 10,
    ...overrides,
  };
}

describe("capture policy", () => {
  it("accepts only a newer fix received within 30 seconds", () => {
    expect(isFreshFix(1_000, 2_000, 999)).toBe(true);
    expect(isFreshFix(999, 2_000, 999)).toBe(false);
    expect(isFreshFix(1_000, 32_001, 999)).toBe(false);
  });

  it("starts a new interval after a logged sample instead of keeping the first", () => {
    const intervalMs = 10_000;
    // The second record starts its own interval: the third sample is not
    // logged just because the first record is long past.
    const first = captureDecision({ receivedAt: 0, intervalMs, accuracyMeters: 10, sameFixWithBetterAccuracy: false, last: undefined });
    expect(first).toEqual({ log: true, reuseId: false });
    const second = captureDecision({ receivedAt: 10_000, intervalMs, accuracyMeters: 10, sameFixWithBetterAccuracy: false, last: { receivedAt: 0, accuracyMeters: 10 } });
    expect(second).toEqual({ log: true, reuseId: false });
    const third = captureDecision({ receivedAt: 15_000, intervalMs, accuracyMeters: 10, sameFixWithBetterAccuracy: false, last: { receivedAt: 10_000, accuracyMeters: 10 } });
    expect(third).toEqual({ log: false, reuseId: false });
    const fourth = captureDecision({ receivedAt: 20_000, intervalMs, accuracyMeters: 10, sameFixWithBetterAccuracy: false, last: { receivedAt: 10_000, accuracyMeters: 10 } });
    expect(fourth).toEqual({ log: true, reuseId: false });
  });

  it("updates the record it just wrote only for a clearly better accuracy", () => {
    const last = { receivedAt: 10_000, accuracyMeters: 20 };
    expect(captureDecision({ receivedAt: 11_000, intervalMs: 10_000, accuracyMeters: 12, sameFixWithBetterAccuracy: false, last })).toEqual({ log: true, reuseId: true });
    expect(captureDecision({ receivedAt: 11_000, intervalMs: 10_000, accuracyMeters: 18, sameFixWithBetterAccuracy: false, last })).toEqual({ log: false, reuseId: false });
    // The improvement window is short; later in the interval it is a new point.
    expect(captureDecision({ receivedAt: 19_000, intervalMs: 10_000, accuracyMeters: 5, sameFixWithBetterAccuracy: false, last }).log).toBe(false);
    // The same GPS fix reported again with better accuracy is always applied.
    expect(captureDecision({ receivedAt: 11_000, intervalMs: 10_000, accuracyMeters: 18, sameFixWithBetterAccuracy: true, last })).toEqual({ log: true, reuseId: true });
  });

  it("requires continuous accurate evidence before stationary mode", () => {
    const samples = Array.from({ length: 19 }, (_, index) => sample(index * 10_000));
    expect(isStationary(samples, 180_000)).toBe(true);
    expect(isStationary(samples.map((item, index) => index === 10 ? { ...item, accuracyMeters: 60 } : item), 180_000)).toBe(false);
    expect(isStationary(samples.map((item, index) => index === 10 ? { ...item, receivedAt: item.receivedAt + 40_000 } : item), 180_000)).toBe(false);
  });

  it("does not require a reported speed when the position never moved", () => {
    const still = Array.from({ length: 19 }, (_, index) => sample(index * 10_000, { speedMps: null }));
    expect(isStationary(still, 180_000)).toBe(true);
    // One reported moving speed still vetoes it.
    expect(isStationary(still.map((item, index) => index === 10 ? { ...item, speedMps: 2 } : item), 180_000)).toBe(false);
  });
});

