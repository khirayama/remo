import { describe, expect, it } from "vitest";
import { dayForKey, shiftDay, weekDays } from "./day";

describe("weekDays", () => {
  it("starts on Sunday and crosses months and years", () => {
    expect(weekDays("2026-12-05")).toEqual(["2026-11-29", "2026-11-30", "2026-12-01", "2026-12-02", "2026-12-03", "2026-12-04", "2026-12-05"]);
    expect(weekDays("2026-11-29")[0]).toBe("2026-11-29");
    expect(weekDays("2027-01-01")[0]).toBe("2026-12-27");
  });
});

describe("shiftDay", () => {
  it("moves by calendar days", () => {
    expect(shiftDay("2026-12-31", 1)).toBe("2027-01-01");
    expect(shiftDay("2026-03-01", -7)).toBe("2026-02-22");
  });
});

describe("dayForKey", () => {
  it("moves by a day, a week or to an end of the week", () => {
    expect(dayForKey("ArrowLeft", "2027-01-01")).toBe("2026-12-31");
    expect(dayForKey("ArrowRight", "2026-12-05")).toBe("2026-12-06");
    expect(dayForKey("PageUp", "2026-12-05")).toBe("2026-11-28");
    expect(dayForKey("PageDown", "2026-12-28")).toBe("2027-01-04");
    expect(dayForKey("Home", "2026-12-02")).toBe("2026-11-29");
    expect(dayForKey("End", "2026-12-02")).toBe("2026-12-05");
    expect(dayForKey("Enter", "2026-12-02")).toBeUndefined();
  });
});
