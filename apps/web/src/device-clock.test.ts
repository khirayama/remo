import { describe, expect, it } from "vitest";
import fixture from "../../../shared/fixtures/clock/cases.json";
import { CLOCK_JUMP_THRESHOLD_MS, ClockAnchor, ClockSample, correctDeviceClock, nearestAnchor } from "./device-clock";

// The expected file is shared with the Android and iOS tests; regenerate it
// with `npx vitest run -u src/device-clock.test.ts` after an intended change
// and make the native implementations match (docs/device-clock.md).
type Case = { name: string; samples: ClockSample[]; anchors: ClockAnchor[] };
const cases = fixture.cases as Case[];

const H = 3_600_000;
const resultOf = (name: string) => {
  const item = cases.find((entry) => entry.name === name)!;
  return new Map(correctDeviceClock(item.samples, item.anchors).map((result) => [result.id, result]));
};
const truthOf = (name: string, id: string) => {
  // The fixture generator puts the true time at bootEpoch + monoMs; boot "1" started two hours before 2026-11-01.
  const sample = cases.find((entry) => entry.name === name)!.samples.find((entry) => entry.id === id)!;
  return sample.monoMs + Date.UTC(2026, 10, 1) - 2 * H;
};

describe("device clock correction", () => {
  it("produces the times every platform expects", async () => {
    const actual = { cases: cases.map((item) => ({ name: item.name, results: correctDeviceClock(item.samples, item.anchors) })) };
    await expect(`${JSON.stringify(actual, null, 2)}\n`).toMatchFileSnapshot("../../../shared/fixtures/clock/cases.expected.json");
  });

  it("moves the hour recorded with a clock set back to the true time", () => {
    const name = "clock set back one hour and restored, no anchors";
    const results = resultOf(name);
    for (const id of ["b19", "b20", "b25", "b29", "b30"]) {
      expect(results.get(id)!.startedAt).toBe(truthOf(name, id));
      expect(results.get(id)!.basis).toBe("inferred");
    }
  });

  it("uses the anchor even when the jumped clock ran longer", () => {
    const name = "clock set forward two days and never restored, anchor before the jump";
    const results = resultOf(name);
    for (const id of ["f00", "f09", "f10", "f29"]) expect(results.get(id)!.startedAt).toBe(truthOf(name, id));
  });

  it("leaves differences below the threshold alone", () => {
    const results = resultOf("anchored differences under the threshold leave the device time");
    const item = cases.find((entry) => entry.name === "anchored differences under the threshold leave the device time")!;
    for (const sample of item.samples) expect(results.get(sample.id)!.startedAt).toBe(sample.deviceStartedAt);
    expect(CLOCK_JUMP_THRESHOLD_MS).toBe(60_000);
  });

  it("picks the later anchor on a tie", () => {
    const anchors = [{ boot: "1", monoMs: 0, serverMs: 0 }, { boot: "1", monoMs: 10, serverMs: 5 }];
    expect(nearestAnchor(anchors, 5)).toBe(anchors[1]);
  });
});
